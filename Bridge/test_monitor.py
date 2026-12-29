"""Run from the LangBot bridge directory with its bridge.py available."""
import unittest
import monitor

class FilterTests(unittest.TestCase):
    def setUp(self):
        self.personal = monitor.bridge.ChatRule("Person", "person")
        self.group = monitor.bridge.ChatRule("Team", "group", "小明")

    def test_person(self):
        rows = [{"incoming": True, "content": "你好"}]
        self.assertTrue(monitor.incoming(self.personal, rows, "你好"))
        self.assertIsNone(monitor.incoming(self.personal, rows, "旧消息"))
        rows[0]["incoming"] = False
        self.assertIsNone(monitor.incoming(self.personal, rows, "你好"))

    def test_mention(self):
        for text, yes in [("普通消息", False), ("@小明2 你好", False),
                          ("@小明 你好", True), ("@小明\u2005你好", True)]:
            result = monitor.incoming(self.group, [{"incoming":True,"content":text}], "某人: "+text)
            self.assertEqual(bool(result),yes)

if __name__=="__main__":
    unittest.main()
