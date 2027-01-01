-- Runs the real plugins/ChatRecorder/client.lua against a stand-in for the 1.62
-- game sandbox and checks the events it reports for each chat channel.
--
-- Only the boundary is faked: SandboxLua's dispatcher, the game's globals, and
-- cjson (decode hands back the table that was queued, so no JSON is parsed).
-- Everything the plugin decides — which channel a message belongs to, its
-- direction, its sender — runs for real.
--
-- usage: luajit client_harness.lua <path to client.lua>

local client_path = assert(arg[1], "usage: luajit client_harness.lua <client.lua>")

local passed, failures = 0, {}
local function check(name, cond, detail)
    if cond then
        passed = passed + 1
    else
        failures[#failures + 1] = name .. (detail and (": " .. tostring(detail)) or "")
    end
end

local SELF_UIN = 100
local SELF_NAME = "本人"
local TEAM_ID = 0 -- TeamupService cannot resolve a team id in this scenario

local events = {}
local logs = {}
local payloads = {}
local handlers = {}
local timers = {}

local cjson_stub = {
    encode = function() return "{}" end,
    decode = function(s) return payloads[s] end,
}
package.preload["cjson"] = function() return cjson_stub end

local function new_context(data, params)
    local key = "payload" .. tostring(#payloads + 1)
    payloads[key] = data
    local payload = params or {}
    payload.data = key
    return { GetParamData = function() return payload end }
end

local function call_handlers(name, context)
    local list = handlers[name] or {}
    for i = 1, #list do
        list[i](context)
    end
    return #list
end

SandboxLua = {
    eventDispatcher = {
        SubscribeEvent = function(_, _owner, name, _extra, fn)
            assert(type(name) == "string", "SubscribeEvent without a name")
            handlers[name] = handlers[name] or {}
            handlers[name][#handlers[name] + 1] = fn
            return { name = name, fn = fn }
        end,
        UnsubscribeEvent = function(_, _owner, name, handle)
            local list = handlers[name] or {}
            local target = type(handle) == "table" and handle.fn or handle
            for i = #list, 1, -1 do
                if target ~= nil and list[i] == target then table.remove(list, i) end
            end
        end,
        Emit = function(_, name, context) return call_handlers(name, context) end,
    },
}

threadpool = {
    env = { c = 0, sec = 0, msec = 0 },
    timer = function(_, _duration, _interval, fn)
        timers[#timers + 1] = fn
        return #timers
    end,
    tick = function() return 0 end,
    kick = function() return true end,
}

AccountManager = {
    getUin = function() return SELF_UIN end,
    getNickName = function() return SELF_NAME end,
    getMultiPlayer = function() return 1 end,
}

CurWorld = { getOWID = function() return 9001 end }
RoomInteractiveData = { curRoomName = "测试房" }
friendservice = { myfriends = {}, chatMessages = {}, groupmsg = { msg = {} }, groupmembers = {} }

function GetFriendDataByUin(uin) return { uin = uin, name = "好友" .. tostring(uin) } end

local teamup_chat_sent = {}
local teamup_chat_manager = {
    reqTeamChat = function(_, data)
        teamup_chat_sent[#teamup_chat_sent + 1] = data
    end,
}

function GetInst(name)
    if name == "TeamupService" then
        return {
            GetTeamID = function() return TEAM_ID end,
            IsInTeam = function() return true end,
        }
    elseif name == "TeamupChatDataManager" then
        return teamup_chat_manager
    end
    return nil
end

-- The game's own globals the plugin wraps. Each records that it was still
-- reached, so wrapping must not swallow the original call.
local called = { CCFE = 0, send_friend = 0, send_group = 0, add_friend = 0, remove_friend = 0 }
function ChatContentFrameEvent() called.CCFE = called.CCFE + 1 end
function ReqSendChatMessage() called.send_friend = called.send_friend + 1 end
function ReqSendGroupChatMessage() called.send_group = called.send_group + 1 end
function AddOrUpdateMyFriend() called.add_friend = called.add_friend + 1 return true end
function RemoveMyFriend() called.remove_friend = called.remove_friend + 1 return true end
function OnPlayerEnter() end
function OnPlayerLeave() end

MWRCClient = {
    sendRemoteEvent = function(_, eventtype, data)
        events[#events + 1] = { type = eventtype, data = data }
    end,
}

print = function(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
    logs[#logs + 1] = table.concat(parts, " ")
end

local chunk = assert(loadfile(client_path))
local ChatRecorder = assert(chunk())
assert(ChatRecorder.OnLoad, "client.lua returned no OnLoad")
ChatRecorder:OnLoad()
assert(ChatRecorder.OnEnable and ChatRecorder:OnEnable(), "OnEnable failed")

-- OnEnable defers the outgoing-team hook until TeamupChatDataManager exists.
for i = 1, #timers do timers[i]() end

local function by_type(eventtype)
    local out = {}
    for i = 1, #events do
        if events[i].type == eventtype then out[#out + 1] = events[i].data end
    end
    return out
end

local function last_of(eventtype)
    local list = by_type(eventtype)
    return list[#list]
end

local function reset() events = {} end

reset()
ChatContentFrameEvent({}, 0, "房间甲", "大家好", false, { src_uin = 55 })
local ev = last_of("chat")
check("room chat is reported", ev ~= nil)
if ev then
    check("room chat channel", ev.channel == "room", ev.channel)
    check("room chat chat_type", ev.chat_type == 0, ev.chat_type)
    check("room chat sender", ev.uin == 55, ev.uin)
    check("room chat speaker", ev.playername == "房间甲", ev.playername)
    check("room chat content", ev.message == "大家好", ev.message)
    check("room chat direction", ev.direction == "incoming", ev.direction)
    check("room chat room id", ev.room_id == 9001, ev.room_id)
    check("room chat room name", ev.room_name == "测试房", ev.room_name)
end
check("room chat still reaches the game frame", called.CCFE == 1, called.CCFE)

reset()
ChatContentFrameEvent({}, 0, "", "我自己说的", false, { src_uin = SELF_UIN })
ev = last_of("chat")
check("own room chat is outgoing", ev ~= nil and ev.direction == "outgoing", ev and ev.direction)
check("own room chat uses own nickname", ev ~= nil and ev.playername == SELF_NAME, ev and ev.playername)

reset()
ChatContentFrameEvent({}, 1, "", "房间甲 进入了房间", false, { src_uin = 0 })
ev = last_of("chat")
check("room tip is a system message", ev ~= nil and ev.chat_type == 5, ev and ev.chat_type)
check("room tip channel", ev ~= nil and ev.channel == "system", ev and ev.channel)
check("room tip sender name", ev ~= nil and ev.playername == "System", ev and ev.playername)

reset()
ChatContentFrameEvent({}, 0, "", "", false, { src_uin = 55 })
check("empty room message is dropped", #by_type("chat") == 0, #by_type("chat"))

reset()
ChatContentFrameEvent({}, 3, "好友甲", "私聊内容", false, { src_uin = 77 })
ev = last_of("chat")
check("incoming friend chat is reported", ev ~= nil)
if ev then
    check("friend chat channel", ev.channel == "friend", ev.channel)
    check("friend chat chat_type", ev.chat_type == 1, ev.chat_type)
    check("friend chat sender", ev.uin == 77, ev.uin)
    check("friend chat target", ev.des_uin == SELF_UIN, ev.des_uin)
end

reset()
ChatContentFrameEvent({}, 3, SELF_NAME, "我发的私聊", false, { src_uin = SELF_UIN })
check("own friend echo is left to the send hook", #by_type("chat") == 0, #by_type("chat"))

reset()
local team_payload = { channle = "TEAM", msg = { uin = 55, nickName = "队友甲", text = "组队消息", time = 1700000000 } }
call_handlers("ON_MSG_RECIVE", new_context(team_payload))
call_handlers("ON_TEAM_MSG_RECIVE", new_context(team_payload))
local team_events = by_type("chat")
check("team chat is reported once", #team_events == 1, #team_events)
ev = team_events[1]
if ev then
    check("team chat channel", ev.channel == "team", ev.channel)
    check("team chat chat_type", ev.chat_type == 3, ev.chat_type)
    check("team chat survives a missing team id", ev.team_id == 0, ev.team_id)
    check("team chat sender", ev.uin == 55, ev.uin)
    check("team chat speaker", ev.playername == "队友甲", ev.playername)
    check("team chat direction", ev.direction == "incoming", ev.direction)
end

reset()
call_handlers("ON_TEAM_MSG_RECIVE", new_context({ channle = "TEAM", msg = { uin = 0, text = "队友甲 加入了队伍", time = 1700000001 } }))
ev = last_of("chat")
check("team system tip is reported", ev ~= nil)
check("team system tip sender name", ev ~= nil and ev.playername == "System", ev and ev.playername)
check("team system tip stays team", ev ~= nil and ev.chat_type == 3, ev and ev.chat_type)

reset()
call_handlers("ON_MSG_RECIVE", new_context({ channle = "FAMILY", msg = { uin = 55, text = "家族消息" } }))
check("unhandled channels are ignored", #by_type("chat") == 0, #by_type("chat"))

reset()
local ok_call, err_call = pcall(teamup_chat_manager.reqTeamChat, teamup_chat_manager, { message = "我发的组队消息" })
check("outgoing team chat passes through", ok_call, err_call)
check("outgoing team chat reaches the game", teamup_chat_sent[#teamup_chat_sent] ~= nil)
ev = last_of("chat")
check("outgoing team chat is reported", ev ~= nil)
if ev then
    check("outgoing team chat channel", ev.channel == "team", ev.channel)
    check("outgoing team chat direction", ev.direction == "outgoing", ev.direction)
    check("outgoing team chat sender", ev.uin == SELF_UIN, ev.uin)
    check("outgoing team chat speaker", ev.playername == SELF_NAME, ev.playername)
end

reset()
ReqSendGroupChatMessage("group-1", "我发的群消息")
check("outgoing group chat reaches the game", called.send_group == 1, called.send_group)
local group_events = by_type("group_chat")
ev = group_events[#group_events]
check("outgoing group chat is reported", ev ~= nil)
if ev then
    check("outgoing group chat channel", ev.channel == "group", ev.channel)
    check("outgoing group chat group id", ev.group_id == "group-1", ev.group_id)
    check("outgoing group chat direction", ev.direction == "outgoing", ev.direction)
end

reset()
friendservice.groupmsg.msg["group-1"] = { list = { { uin = 55, text = "群消息内容", time = 1700000002 } } }
friendservice.groupmembers[55] = { name = "群友甲" }
call_handlers("ON_GROUPCHAT_MSG_RECIVE", new_context(nil, { uin = 55, groupid = "group-1" }))
ev = last_of("group_chat")
check("incoming group chat is reported", ev ~= nil)
if ev then
    check("incoming group chat channel", ev.channel == "group", ev.channel)
    check("incoming group chat sender", ev.uin == 55, ev.uin)
    check("incoming group chat speaker", ev.playername == "群友甲", ev.playername)
    check("incoming group chat direction", ev.direction == "incoming", ev.direction)
end

reset()
friendservice.groupmsg.msg["group-1"] = { list = { { uin = SELF_UIN, text = "我自己的群消息", time = 1700000003 } } }
call_handlers("ON_GROUPCHAT_MSG_RECIVE", new_context(nil, { uin = SELF_UIN, groupid = "group-1" }))
check("own group echo is left to the send hook", #by_type("group_chat") == 0, #by_type("group_chat"))

reset()
ReqSendChatMessage(SELF_UIN, 77, "我发的私聊")
check("outgoing friend chat reaches the game", called.send_friend == 1, called.send_friend)
ev = last_of("send_friend_msg")
check("outgoing friend chat is reported", ev ~= nil)
if ev then
    check("outgoing friend chat channel", ev.channel == "friend", ev.channel)
    check("outgoing friend chat direction", ev.direction == "outgoing", ev.direction)
    check("outgoing friend chat target", ev.des_uin == 77, ev.des_uin)
end

for i = 1, #logs do
    check("hook logged no error (" .. logs[i] .. ")", not logs[i]:find("error"), logs[i])
end

io.write(string.format("passed=%d failed=%d\n", passed, #failures))
for i = 1, #failures do io.write("FAIL " .. failures[i] .. "\n") end
os.exit(#failures == 0 and 0 or 1)
