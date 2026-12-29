"""Monterey desktop monitor. Runs next to the existing LangBot bridge."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path.cwd()
sys.path.insert(0, str(ROOT))
import bridge


def cli(*args, rule=None):
    env = dict(os.environ, WECHAT_OCR_POLL="1", WECHAT_OCR_TARGET=rule.name if rule else "",
               WECHAT_OCR_GROUP=rule.name if rule and rule.chat_type == "group" else "")
    result = subprocess.run([str(ROOT / "wechat"), *args, "--json"], env=env,
                            capture_output=True, text=True, timeout=45)
    if result.returncode:
        raise RuntimeError(result.stderr.strip()[:160])
    return json.loads(result.stdout)


def sidebar(rules):
    rows = cli("list")
    output = {}
    for name in rules:
        hits = [r for r in rows if r.get("name") == name]
        if len(hits) == 1:
            output[name] = hits[0]["preview"]
    return output


def read(rule):
    return cli("read", rule.name, "-n", "12", rule=rule)


def compact(text):
    return re.sub(r"\s+", "", text)


def incoming(rule, rows, preview):
    if not rows or not rows[-1].get("incoming") or not preview:
        return None
    text = rows[-1]["content"].strip()
    group = rule.chat_type == "group"
    preview = re.sub(r"^\s*[【\[]有人@我[】\]]\s*", "", preview)
    if not bridge.matches_sidebar_preview(compact(text), compact(preview), is_group=group):
        return None
    if group:
        # Vision may split @ and the nickname with a space.
        text = re.sub(r"[@＠]\s*" + re.escape(rule.at_alias), "@" + rule.at_alias, text)
    return bridge.build_inbound_payload(rule, text)


def check(rules):
    for rule in rules.values():
        rows = read(rule)
        preview = sidebar([rule.name]).get(rule.name)
        if preview is None:
            raise RuntimeError("Missing sidebar row")
        if rows and rows[-1].get("incoming") and not bridge.matches_sidebar_preview(compact(rows[-1]["content"]), compact(preview), is_group=rule.chat_type=="group"):
            print(rule.name, "预览文字不一致，实际运行时将跳过")
        result = cli("reply", "--dry-run", rule.name, "check", rule=rule)
        if not result["dryRun"] or result["sent"]:
            raise RuntimeError("Dry run failed")
        print(rule.name, "已核对标题和输入区，未发送", len(rows))


def run(cfg, rules, client):
    last = {}
    seen = {}
    for name, rule in rules.items():
        try:
            baseline = read(rule)
            seen[name] = bridge.digest([name, [compact(r["content"]) for r in baseline[-3:]]])
        except Exception:
            print(name, "初始读取失败，等侧栏基线建立后再监听")
    missing = set()
    while True:
        try:
            current = sidebar(rules)
            for name, rule in rules.items():
                if name not in current:
                    if name not in missing:
                        print(name, "侧栏未找到唯一匹配，暂停该会话")
                    missing.add(name)
                    continue
                missing.discard(name)
                preview = current[name]
                if name not in last:
                    last[name] = preview
                    print(name, "已记录基线，等待新消息")
                    continue
                if not preview or compact(preview) == compact(last[name]):
                    continue
                rows = read(rule)
                payload = incoming(rule, rows, preview)
                last[name] = preview
                if not payload:
                    continue
                fingerprint = bridge.digest([name, [compact(r["content"]) for r in rows[-3:]]])
                if seen.get(name) == fingerprint:
                    continue
                seen[name] = fingerprint
                if bridge.should_skip_prefix(rows[-1]["content"], cfg.get("self_prefixes", [])):
                    continue
                key = bridge.digest([fingerprint, int(time.time() // 60)])
                reply = client.ask(payload, idempotency_key=key)
                if not reply:
                    continue
                # Ignore a stale response if the conversation changed during inference.
                if read(rule) != rows:
                    print(name, "内容已变化，跳过旧回复")
                    continue
                reply = reply[:int(cfg.get("max_reply_chars", 2000))]
                if not reply.strip():
                    continue
                result = cli("reply", name, reply, rule=rule)
                if result.get("sent"):
                    print(name, "已提交回复")
        except Exception as exc:
            print("本轮跳过，不重发", str(exc)[:180] if isinstance(exc, RuntimeError) else type(exc).__name__)
        time.sleep(max(2, float(cfg.get("poll_interval", 3))))


def main():
    lock = bridge.acquire_lock()
    cfg = bridge.load_config_file(ROOT / "config.json")
    items = cfg["chats"]
    rules = {r["name"]: bridge.ChatRule(r["name"], r["type"], r.get("at_alias", "")) for r in items}
    if not rules or len(rules) != len(items) or any(n.startswith("替换成") for n in rules):
        raise SystemExit("请检查白名单")
    client = bridge.LangBotClient(bridge.load_langbot_config(ROOT / "data/langbot.db"))
    if client.health().get("code") != 0:
        raise SystemExit("LangBot 未就绪")
    if sys.argv[1:] == ["--check"]:
        return check(rules)
    if sys.argv[1:] != ["--live"] or cfg.get("dry_run") is not False:
        raise SystemExit("需要 --live 且 dry_run 为 false")
    print("已启动白名单自动回复，群聊仅响应指定的 @。Ctrl+C 停止。")
    run(cfg, rules, client)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("已停止")
