import shutil
import subprocess
from pathlib import Path

from chatrecorder.db import ChatDB, classify_chat_type
from chatrecorder.plugin import ChatRecorderPlugin

SELF_UIN = 100
ROOT = Path(__file__).resolve().parents[1]


def make_plugin(tmp_path):
    plugin = ChatRecorderPlugin()
    plugin.chatdb = ChatDB(str(tmp_path / "chat_records_100.db"))
    plugin.current_uin = SELF_UIN
    plugin.last_room_id = 0
    plugin.last_room_name = ""
    plugin.last_team_id = 0
    plugin.last_active_room_session_id = None
    plugin.last_active_team_session_id = None
    return plugin


def rows(plugin):
    fetched = plugin.chatdb.conn.execute("SELECT * FROM messages ORDER BY id").fetchall()
    return [dict(r) for r in fetched]


def test_channel_decides_the_type_even_without_a_team_id():
    assert classify_chat_type(3, 0, "team") == (3, "team")
    assert classify_chat_type(3, 77, "friend") == (1, "friend")
    assert classify_chat_type(0, 0, "room") == (0, "room")
    assert classify_chat_type(1, 0, "system") == (5, "room")
    assert classify_chat_type(3, 0, "group") == (2, "group")


def test_payload_without_channel_keeps_the_legacy_routing():
    assert classify_chat_type(3, 77) == (3, "team")
    assert classify_chat_type(3, 0) == (1, "friend")
    assert classify_chat_type(0, 0) == (0, "room")
    assert classify_chat_type(5, 0) == (0, "room")


def test_room_chat_is_recorded_from_the_display_hook(tmp_path):
    plugin = make_plugin(tmp_path)
    plugin.on_chat(
        {
            "channel": "room",
            "chat_type": 0,
            "uin": 55,
            "playername": "房间甲",
            "message": "大家好",
            "msgtype": 0,
            "room_id": 9001,
            "room_name": "测试房",
            "direction": "incoming",
        }
    )
    (row,) = rows(plugin)
    assert row["message_type"] == "room"
    assert row["chat_type"] == 0
    assert row["uin"] == 55
    assert row["playername"] == "房间甲"
    assert row["room_id"] == 9001
    assert row["direction"] == "incoming"
    assert row["session_id"] > 0
    plugin.chatdb.close()


def test_own_room_chat_is_outgoing(tmp_path):
    plugin = make_plugin(tmp_path)
    plugin.on_chat(
        {
            "channel": "room",
            "chat_type": 0,
            "uin": SELF_UIN,
            "playername": "本人",
            "message": "我自己",
            "msgtype": 0,
            "room_id": 9001,
            "direction": "outgoing",
        }
    )
    (row,) = rows(plugin)
    assert row["direction"] == "outgoing"
    assert row["chat_type"] == 0
    plugin.chatdb.close()


def test_room_tip_is_a_system_message(tmp_path):
    plugin = make_plugin(tmp_path)
    plugin.on_chat(
        {
            "channel": "system",
            "chat_type": 5,
            "uin": 0,
            "playername": "System",
            "message": "房间甲 进入了房间",
            "msgtype": 1,
            "room_id": 9001,
            "direction": "incoming",
        }
    )
    (row,) = rows(plugin)
    assert row["chat_type"] == 5
    assert row["message_type"] == "room"
    assert row["playername"] == "System"
    assert plugin.chatdb.conn.execute("SELECT COUNT(*) FROM players").fetchone()[0] == 0
    plugin.chatdb.close()


def test_team_chat_without_a_team_id_is_still_team(tmp_path):
    plugin = make_plugin(tmp_path)
    plugin.on_chat(
        {
            "channel": "team",
            "chat_type": 3,
            "uin": 55,
            "playername": "队友甲",
            "message": "组队消息",
            "msgtype": 3,
            "team_id": 0,
            "time": 1700000000,
            "direction": "incoming",
        }
    )
    (row,) = rows(plugin)
    assert row["message_type"] == "team"
    assert row["chat_type"] == 3
    assert row["session_id"] > 0
    assert row["direction"] == "incoming"
    plugin.chatdb.close()


def test_outgoing_team_chat_keeps_the_sender(tmp_path):
    plugin = make_plugin(tmp_path)
    plugin.on_chat(
        {
            "channel": "team",
            "chat_type": 3,
            "uin": SELF_UIN,
            "playername": "本人",
            "message": "我发的组队消息",
            "msgtype": 3,
            "team_id": 42,
            "direction": "outgoing",
        }
    )
    (row,) = rows(plugin)
    assert row["direction"] == "outgoing"
    assert row["uin"] == SELF_UIN
    assert row["playername"] == "本人"
    assert row["message_type"] == "team"
    plugin.chatdb.close()


def test_incoming_friend_chat_is_addressed_to_the_owner(tmp_path):
    plugin = make_plugin(tmp_path)
    plugin.on_chat(
        {
            "channel": "friend",
            "chat_type": 1,
            "uin": 77,
            "playername": "好友甲",
            "message": "私聊内容",
            "msgtype": 3,
            "direction": "incoming",
        }
    )
    (row,) = rows(plugin)
    assert row["message_type"] == "friend"
    assert row["chat_type"] == 1
    assert row["des_uin"] == SELF_UIN
    assert row["session_id"] == 0
    plugin.chatdb.close()


def test_repeated_friend_chat_is_deduplicated(tmp_path):
    plugin = make_plugin(tmp_path)
    payload = {
        "channel": "friend",
        "chat_type": 1,
        "uin": 77,
        "playername": "好友甲",
        "message": "私聊内容",
        "msgtype": 3,
        "direction": "incoming",
    }
    plugin.on_chat(dict(payload))
    plugin.on_chat(dict(payload))
    assert len(rows(plugin)) == 1
    plugin.chatdb.close()


def test_group_chat_is_its_own_message_type(tmp_path):
    plugin = make_plugin(tmp_path)
    plugin.on_chat(
        {
            "channel": "room",
            "chat_type": 0,
            "uin": 55,
            "playername": "房间甲",
            "message": "房间消息",
            "msgtype": 0,
            "room_id": 9001,
            "direction": "incoming",
        }
    )
    room_session_id = rows(plugin)[0]["session_id"]
    plugin.on_group_chat(
        {
            "channel": "group",
            "group_id": "group-1",
            "uin": 66,
            "playername": "群友甲",
            "message": "群消息",
            "room_id": 9001,
            "direction": "incoming",
        }
    )
    group_row = rows(plugin)[-1]
    assert group_row["message_type"] == "group"
    assert group_row["chat_type"] == 2
    assert group_row["session_id"] == room_session_id
    context = plugin.chatdb.get_context_messages(group_row["id"], "group")
    assert context["target"] is not None
    plugin.chatdb.close()


def test_outgoing_group_chat_is_outgoing(tmp_path):
    plugin = make_plugin(tmp_path)
    plugin.on_group_chat(
        {
            "channel": "group",
            "group_id": "group-1",
            "uin": SELF_UIN,
            "playername": "本人",
            "message": "我发的群消息",
            "direction": "outgoing",
        }
    )
    (row,) = rows(plugin)
    assert row["direction"] == "outgoing"
    assert row["message_type"] == "group"
    assert row["session_id"] == 0
    plugin.chatdb.close()


def test_client_lua_reports_every_channel(tmp_path):
    if shutil.which("luajit") is None:
        import pytest

        pytest.skip("luajit is not installed")
    result = subprocess.run(
        ["luajit", "tests/lua/client_harness.lua", "client.lua"],
        cwd=ROOT,
        capture_output=True,
        text=True,
        timeout=120,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert "failed=0" in result.stdout
