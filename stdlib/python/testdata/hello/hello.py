# Exercises the stdlib/python smoke target: it is run by the pinned CPython
# with the fetched six dependency in a hermetic container.

import six


def version() -> str:
    return six.__version__


def main() -> None:
    print("hello from python", version())


if __name__ == "__main__":
    main()
