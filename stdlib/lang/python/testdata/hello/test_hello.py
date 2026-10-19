import unittest

import hello


class HelloTest(unittest.TestCase):
    def test_six_is_installed(self) -> None:
        # six comes from the venv python.pkg fetched, not the base interpreter.
        self.assertEqual(hello.version(), "1.17.0")


if __name__ == "__main__":
    unittest.main()
