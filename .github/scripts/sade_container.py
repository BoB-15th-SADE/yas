"""Read the JAR launch path and Spring management endpoint of an inspected container."""

import json
import os
import posixpath
import re
import sys
from zipfile import ZipFile


def jar_path(container):
    path = os.getenv("SADE_CONTAINER_JAR_PATH")
    if not path:
        args = container["Args"]
        if "-jar" not in args or args.index("-jar") + 1 == len(args):
            raise ValueError("Set SADE_CONTAINER_JAR_PATH for a container without a direct -jar command")
        path = args[args.index("-jar") + 1]
        path = posixpath.join(container["Config"]["WorkingDir"] or "/", path)
    if not path.startswith("/") or not path.endswith(".jar") or any(char in path for char in "\0\r\n"):
        raise ValueError("Expected an absolute container JAR path")
    return posixpath.normpath(path)


def spring_mappings(container, jar):
    with ZipFile(jar) as archive:
        name = "BOOT-INF/classes/application.properties"
        properties = dict(re.findall(r"^[ \t]*([\w.-]+)[ \t]*[:=][ \t]*(.*?)[ \t]*$",
                                     archive.read(name).decode(), re.M)) if name in archive.namelist() else {}
    env = dict(item.split("=", 1) for item in container["Config"]["Env"] or [] if "=" in item)
    overrides = dict(arg[2:].split("=", 1) for arg in container["Args"] if arg.startswith("--") and "=" in arg)

    def value(name, default):
        key = name.replace(".", "_").upper()
        configured = env.get(key.replace("-", ""), env.get(key.replace("-", "_"), properties.get(name, default)))
        raw = overrides.get(name, configured)
        if placeholder := re.fullmatch(r"\$\{([^}:]+)(?::([^}]*))?}", raw):
            return env.get(placeholder[1], placeholder[2] if placeholder[2] is not None else default)
        return raw

    context = os.getenv("SADE_CONTEXT_PATH")
    if context is None or context == "":
        context = value("server.servlet.context-path", "")
    server_port = value("server.port", "8080")
    management_port = value("management.server.port", server_port)
    port = os.getenv("SADE_MAPPINGS_PORT") or management_port
    base = value("management.server.base-path", "") if management_port != server_port else context
    endpoint = value("management.endpoints.web.base-path", "/actuator")
    mapping = value("management.endpoints.web.path-mapping.mappings", "mappings")
    path = os.getenv("SADE_MAPPINGS_PATH") or "/" + "/".join(
        part.strip("/") for part in (base, endpoint, mapping) if part.strip("/")
    )
    if not re.fullmatch(r"[0-9]{1,5}", port) or not 0 < int(port) <= 65535:
        raise ValueError("Set SADE_MAPPINGS_PORT to the container's active management port")
    if not re.fullmatch(r"/[^\s?#]*", path):
        raise ValueError("Set SADE_MAPPINGS_PATH to an absolute loopback endpoint path")
    profiles = value("spring.profiles.active", "").split(",")
    profile = "+".join(part.strip() for part in profiles if part.strip())
    return {"port": port, "path": path, "context": context, "profile": profile}


def main():
    command, *args = sys.argv[1:]
    container, = json.load(sys.stdin)
    if command == "jar":
        print(jar_path(container))
    elif command == "mappings":
        print(json.dumps(spring_mappings(container, *args)))
    else:
        raise ValueError("Expected jar or mappings")


if __name__ == "__main__":
    main()
