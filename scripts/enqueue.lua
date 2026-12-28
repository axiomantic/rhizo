-- scripts/enqueue.lua
-- Pushes a task message onto a shared, load-balanced competing-consumers work queue.
-- ARGV[1]: prefix (e.g. "rhizo:")
-- ARGV[2]: queue name (e.g. "tasks" -> key prefix .. "queue:" .. queue_name)
-- ARGV[3]: message JSON string
-- ARGV[4]: queue TTL seconds (default 604800)
-- ARGV[5]: optional affinity flag ("1" routes to queue:{<qname>}:affinity)

local prefix = ARGV[1]
if not prefix or prefix == "" then
    return redis.error_reply("ERR: Missing prefix")
end

local qname = ARGV[2]
if not qname or qname == "" then
    return redis.error_reply("ERR: Missing queue name")
end
qname = string.lower(qname)

local msg_json = ARGV[3]
if not msg_json or msg_json == "" then
    return redis.error_reply("ERR: Missing message payload")
end

local ttl = tonumber(ARGV[4]) or 604800
local force_affinity = (ARGV[5] == "1")

local function has_requires(json_str)
    local ok, decoded = pcall(cjson.decode, json_str)
    if not ok or type(decoded) ~= "table" then
        return false
    end
    local req = decoded["requires"]
    if type(req) ~= "table" then
        return false
    end
    for _, v in pairs(req) do
        if type(v) == "string" and v ~= "" then
            return true
        elseif type(v) == "table" and next(v) ~= nil then
            return true
        elseif v ~= nil and v ~= false and v ~= cjson.null and type(v) ~= "string" and type(v) ~= "table" then
            return true
        end
    end
    return false
end

local key
if string.sub(qname, 1, 4) == "dlq:" then
    key = prefix .. "queue:dlq:{" .. string.sub(qname, 5) .. "}"
elseif force_affinity or has_requires(msg_json) then
    key = prefix .. "queue:{" .. qname .. "}:affinity"
else
    key = prefix .. "queue:{" .. qname .. "}"
end
local len = redis.call('LPUSH', key, msg_json)
redis.call('EXPIRE', key, ttl)
return len
