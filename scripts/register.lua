-- scripts/register.lua
-- Registers an agent, records tags and metadata, and arms an expiring heartbeat.
-- Cleans up previously indexed tags if re-registering with a new tag set.
-- ARGV[1]: prefix (e.g. "rhizo:")
-- ARGV[2]: agent name (e.g. "alice")
-- ARGV[3]: tags comma-separated (e.g. "rhizo,backend,ticket-104")
-- ARGV[4]: heartbeat TTL seconds (default 150)
-- ARGV[5]: optional project name
-- ARGV[6]: optional force_steal flag (1 or 0)
-- ARGV[7]: optional host name
-- ARGV[8]: optional machine_id
-- ARGV[9]: optional os (e.g. "darwin", "linux", "windows")
-- ARGV[10]: optional arch (e.g. "arm64", "x86_64")
-- ARGV[11]: optional repo_id
-- ARGV[12]: optional capabilities CSV (sorted lowercase)

local prefix = ARGV[1]
local name = ARGV[2]

if not prefix or prefix == "" or not name or name == "" then
    return redis.error_reply("ERR: Missing prefix or agent name")
end

name = string.lower(name)

local tags_csv = ARGV[3] or ""
local ttl = tonumber(ARGV[4]) or 150
local proj = ARGV[5] or ""
local force_steal = tonumber(ARGV[6] or 0)

-- Ownership Guard: Prevent silent cross-project agent hijacking
if proj ~= "" then
    local existing_proj = redis.call('HGET', prefix .. 'agent:' .. name, 'project')
    if existing_proj and existing_proj ~= "" and string.lower(existing_proj) ~= string.lower(proj) then
        if force_steal ~= 1 then
            return redis.error_reply("ERR_CROSS_PROJECT_TAKEOVER: Agent '" .. name .. "' is actively owned by project '" .. existing_proj .. "'. Cross-project takeover denied. Pass --force-steal to override.")
        end
    end
end

local mock_offset = tonumber(redis.call('GET', prefix .. 'mock_time_offset') or 0)
local now = tonumber(redis.call('TIME')[1]) + mock_offset

-- 1. Refresh Heartbeat
redis.call('SET', prefix .. 'heartbeat:' .. name, '1', 'EX', ttl)

-- 1b. Clear any temporary reservation hold
redis.call('DEL', prefix .. 'held_name:' .. name)

-- 2. Clean up any previous tags if this agent was already registered
local old_tags = redis.call('HGET', prefix .. 'agent:' .. name, 'tags')
if old_tags and old_tags ~= "" then
    for old_tag in string.gmatch(old_tags, "([^,]+)") do
        local tr = string.match(old_tag, "^%s*(.-)%s*$")
        if tr ~= "" then
            redis.call('SREM', prefix .. 'tag:' .. tr, name)
            local tr_low = string.lower(tr)
            if tr_low ~= tr then redis.call('SREM', prefix .. 'tag:' .. tr_low, name) end
        end
    end
end

-- 3. Add to active roster and store metadata
redis.call('SADD', prefix .. 'active_agents', name)
local hset_args = {
    prefix .. 'agent:' .. name,
    'tags', tags_csv,
    'last_seen', now,
    'heartbeat_ttl', ttl
}
if proj ~= "" then
    table.insert(hset_args, 'project')
    table.insert(hset_args, proj)
    redis.call('SADD', prefix .. 'tag:' .. string.lower(proj), name)
end
if ARGV[7] ~= nil and ARGV[7] ~= "" then
    table.insert(hset_args, 'host')
    table.insert(hset_args, ARGV[7])
end
if ARGV[8] ~= nil and ARGV[8] ~= "" then
    table.insert(hset_args, 'machine_id')
    table.insert(hset_args, ARGV[8])
end
if ARGV[9] ~= nil and ARGV[9] ~= "" then
    table.insert(hset_args, 'os')
    table.insert(hset_args, string.lower(ARGV[9]))
end
if ARGV[10] ~= nil and ARGV[10] ~= "" then
    table.insert(hset_args, 'arch')
    table.insert(hset_args, string.lower(ARGV[10]))
end
if ARGV[11] ~= nil and ARGV[11] ~= "" then
    table.insert(hset_args, 'repo_id')
    table.insert(hset_args, string.lower(ARGV[11]))
end
if ARGV[12] ~= nil then
    table.insert(hset_args, 'capabilities')
    table.insert(hset_args, string.lower(ARGV[12]))
end
redis.call('HSET', unpack(hset_args))

-- 4. Index new tags
for tag in string.gmatch(tags_csv, "([^,]+)") do
    local trimmed = string.match(tag, "^%s*(.-)%s*$")
    if trimmed ~= "" then
        redis.call('SADD', prefix .. 'tag:' .. trimmed, name)
        local low_trim = string.lower(trimmed)
        if low_trim ~= trimmed then redis.call('SADD', prefix .. 'tag:' .. low_trim, name) end
    end
end
redis.call("PUBLISH", prefix .. "events:monitor", cjson.encode({ domain = "agent", action = "register", agent = name }))
return "OK"
