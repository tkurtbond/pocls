import unittest

from pocls import positions


class Positions(unittest.TestCase):
    def test_ascii(self):
        self.assertEqual(positions.char_to_client("abc", 2, "utf-16"), 2)
        self.assertEqual(positions.client_to_char("abc", 2, "utf-8"), 2)
        self.assertEqual(positions.poc_to_char("\tx := 1", 2), 1)

    def test_wide(self):
        line = "s := \"é𝄞\"; x"
        x = line.index("x")
        self.assertEqual(positions.char_to_client(line, x, "utf-8"), x + 1 + 3)
        self.assertEqual(positions.char_to_client(line, x, "utf-16"), x + 1)
        self.assertEqual(positions.char_to_client(line, x, "utf-32"), x)
        for enc in ("utf-8", "utf-16", "utf-32"):
            self.assertEqual(positions.client_to_char(line, positions.char_to_client(line, x, enc), enc), x)
        # poc counts bytes from 1
        self.assertEqual(positions.poc_to_char(line, len(positions.encode(line[:x])) + 1), x)

    def test_latin1_bytes(self):
        text = positions.decode(b"(* caf\xe9 *) x")
        x = text.index("x")
        self.assertEqual(positions.poc_to_char(text, 12), x)
        self.assertEqual(positions.encode(text), b"(* caf\xe9 *) x")

    def test_split_lines(self):
        self.assertEqual(positions.split_lines("a\r\nb\nc"), ["a", "b", "c"])


if __name__ == "__main__":
    unittest.main()
