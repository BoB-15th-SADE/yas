"""Read the JAR launch path of an inspected container."""

import json
import os
import posixpath
import sys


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


def main():
    if sys.argv[1:] != ["jar"]:
        raise ValueError("Expected jar")
    container, = json.load(sys.stdin)
    print(jar_path(container))


if __name__ == "__main__":
    main()
