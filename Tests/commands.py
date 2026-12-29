"""Run after compiling ./wechat. Optional live tests open chats and may mark them read."""
import json
import os
from pathlib import Path
import re
import subprocess
import unittest
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "Sources/main.swift").read_text()
CHAT = os.getenv("WECHAT_TEST_CHAT")
TARGET = os.getenv("WECHAT_TEST_TARGET")
CONTACT = os.getenv("WECHAT_TEST_CONTACT")
GROUP = os.getenv("WECHAT_TEST_GROUP")


def run_cli(*args):
    return subprocess.run([ROOT / "wechat", *args], capture_output=True, text=True, timeout=20)


class Commands(unittest.TestCase):
    def test_modern_coverage(self):
        def cases(block):
            return {name for row in re.findall(r'^\s*case ("[^:]+):', block, re.M)
                    for name in re.findall(r'"(\w+)"', row)}

        legacy = SOURCE.split("if drySend || forwardDry", 1)[1].split("func printHelp()", 1)[0]
        modern = SOURCE.split("func modernCommand(", 1)[1].split("var args = Array(CommandLine", 1)[0]
        shared = {"contacts", "groups", "favorites", "tab", "send", "reply", "quote", "at"}
        self.assertGreater(len(cases(legacy)), 35)
        self.assertEqual(cases(legacy) - cases(modern) - shared, set())

    def test_attachment_arguments(self):
        missing = str(ROOT / "Tests" / "missing attachment.jpg")
        for command in ["sendfile", "sendimg"]:
            for args in [("chat", missing), ("chat", "--", missing),
                         ("--dry-run", "chat name", missing), ("chat", "--", missing, "--dry-run")]:
                with self.subTest(command=command, args=args):
                    result = run_cli(command, *args)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("File unreadable: " + missing, result.stderr)
            for args in [("chat",), ("chat", "--"), ("--", missing)]:
                self.assertIn("Usage:", run_cli(command, *args).stderr)

    def test_chatsearch_arguments_and_window(self):
        start = SOURCE.index("struct ChatSearchRequest {")
        end = SOURCE.index("func searchChatHistory(", start)
        cases = r"""
let request = ChatSearchRequest(["test01", "接龙"])!
precondition(request.name == "test01" && request.keyword == "接龙")
precondition(request.matchesWindow("\"test01\"的聊天记录(2)"))
precondition(!request.matchesWindow("\"test010\"的聊天记录(2)"))
precondition(!request.matchesWindow("test01"))
precondition(ChatSearchRequest(["test01"])!.keyword.isEmpty)
precondition(ChatSearchRequest(["test 01", "a", "b"])!.keyword == "a b")
precondition(ChatSearchRequest(["test", "01", "--", "接龙"])!.name == "test 01")
precondition(ChatSearchRequest(["", "接龙"]) == nil)
precondition(ChatSearchRequest(["test01", "--"]) == nil)
"""
        with tempfile.TemporaryDirectory() as temp:
            script = Path(temp) / "search.swift"
            script.write_text("import Foundation\n" + SOURCE[start:end] + cases)
            subprocess.run(["swift", "-module-cache-path", temp, script], check=True)

    def test_help_without_window(self):
        proc = run_cli("--help")
        self.assertEqual(proc.returncode, 0)
        self.assertIn("forward [--dry-run]", proc.stdout)

    def test_invalid_arguments_before_accessibility(self):
        for args in [("forward",), ("forward", "chat", "--"), ("forward", "--", "target"),
                     ("forward", "a", "--", "b", "--", "c"), ("search",), ("info",), ("members",)]:
            with self.subTest(args=args):
                result = run_cli(*args)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Usage:", result.stderr)

    @unittest.skipUnless(GROUP, "set WECHAT_TEST_GROUP to an exact group name")
    def test_group_commands(self):
        def query(command):
            result = run_cli(command, GROUP, "--json")
            self.assertEqual(result.returncode, 0, result.stderr)
            return json.loads(result.stdout)

        members = query("members")
        info = query("groupinfo")
        status = query("isgroup")
        self.assertEqual(members["group"], GROUP)
        self.assertEqual(info["name"], GROUP)
        self.assertTrue(status["isGroup"])
        self.assertEqual(info["members"], status["members"])
        self.assertEqual(members["count"], info["members"])
        self.assertGreater(len(members["members"]), 0)

    @unittest.skipUnless(CONTACT, "set WECHAT_TEST_CONTACT to an exact contact name")
    def test_contact_search(self):
        result = run_cli("contacts", CONTACT, "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = json.loads(result.stdout)
        self.assertTrue(rows)
        self.assertEqual(rows[0]["name"], CONTACT)
        for row in rows:
            self.assertFalse(row["isGroupHeader"])
            self.assertIn(CONTACT.casefold(), row["name"].casefold())
            self.assertNotIn(row["group"], {"群聊", "聊天记录", "Group Chat", "Chat History"})

    @unittest.skipUnless(CHAT, "set WECHAT_TEST_CHAT for live checks")
    def test_live(self):
        def query(*args):
            result = run_cli(*args, "--json")
            self.assertEqual(result.returncode, 0, result.stderr)
            return json.loads(result.stdout)

        self.assertIn("totalChats", query("status"))
        self.assertEqual(query("open", CHAT)["opened"], CHAT)
        self.assertTrue(query("search", CHAT))
        self.assertIn("name", query("info", CHAT))
        self.assertIn("isGroup", query("isgroup", CHAT))
        self.assertFalse(query("forward", "--dry-run", CHAT)["sent"])
        if TARGET:
            self.assertFalse(query("forward", "--dry-run", CHAT, "--", TARGET)["sent"])
        for command in ["send", "reply", "quote"]:
            self.assertTrue(query(command, "--dry-run", CHAT, "test")["dryRun"])


if __name__ == "__main__":
    unittest.main()
