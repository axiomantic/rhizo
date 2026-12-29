-- scripts/claim.lua
-- Non-destructively claims a task from a work queue with a lease TTL.
-- Automatically reclaims expired leases and routes to DLQ after max_retries.
-- ARGV[1]: prefix (e.g. "rhizo:")
-- ARGV[2]: queue name (e.g. "render_jobs")
-- ARGV[3]: agent name (e.g. "worker-1")
-- ARGV[4]: lease duration in seconds (default 120)
-- ARGV[5]: max retries before moving to DLQ (default 3)
-- ARGV[6]: optional affinity queue scan limit (default 64)

local prefix = ARGV[1]
if not prefix or prefix == "" then
    return redis.error_reply("ERR: Missing prefix")
end

local qname = ARGV[2]
if not qname or qname == "" then
    return redis.error_reply("ERR: Missing queue name")
end
qname = string.lower(qname)

local agent = string.lower(ARGV[3] or "unknown")
local lease_sec = math.max(1, tonumber(ARGV[4]) or 120)
local max_retries = math.max(1, tonumber(ARGV[5]) or 3)
local scan_limit = math.max(1, tonumber(ARGV[6]) or 64)

local queue_key = prefix .. "queue:{" .. qname .. "}"
local affinity_key = prefix .. "queue:{" .. qname .. "}:affinity"
local leases_key = prefix .. "leases:{" .. qname .. "}"
local dlq_key = prefix .. "queue:dlq:{" .. qname .. "}"
local attempts_key = prefix .. "attempts:{" .. qname .. "}"

local now_ts = tonumber(redis.call('TIME')[1])

local function has_requires_obj(decoded)
    if type(decoded) ~= "table" then return false end
    local req = decoded["requires"]
    if type(req) ~= "table" then return false end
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

local function parse_caps_set(csv)
    local set = {}
    if not csv or csv == false or csv == "" then return set end
    for item in string.gmatch(csv, "([^,]+)") do
        local tr = string.match(item, "^%s*(.-)%s*$")
        if tr and tr ~= "" then
            set[string.lower(tr)] = true
        end
    end
    return set
end

local function is_json_array(t)
    if type(t) ~= "table" then return false end
    local count = 0
    local max_idx = 0
    for k, _ in pairs(t) do
        if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
            return false
        end
        count = count + 1
        if k > max_idx then
            max_idx = k
        end
    end
    return count == max_idx and count == #t
end

local function matches_requires(req, w_os, w_arch, w_repo, w_caps)
    if type(req) ~= "table" then return true end
    for k, v in pairs(req) do
        if k ~= "os" and k ~= "arch" and k ~= "repo_id" and k ~= "capabilities" then
            if v ~= nil and v ~= false and v ~= cjson.null and v ~= "" then
                return false
            end
        end
    end
    if req["os"] and req["os"] ~= cjson.null and tostring(req["os"]) ~= "" then
        if not w_os or w_os == "" or string.lower(w_os) ~= string.lower(tostring(req["os"])) then
            return false
        end
    end
    if req["arch"] and req["arch"] ~= cjson.null and tostring(req["arch"]) ~= "" then
        if not w_arch or w_arch == "" or string.lower(w_arch) ~= string.lower(tostring(req["arch"])) then
            return false
        end
    end
    if req["repo_id"] and req["repo_id"] ~= cjson.null and tostring(req["repo_id"]) ~= "" then
        if not w_repo or w_repo == "" or string.lower(w_repo) ~= string.lower(tostring(req["repo_id"])) then
            return false
        end
    end
    local req_caps = req["capabilities"]
    if req_caps ~= nil and req_caps ~= cjson.null then
        if not is_json_array(req_caps) then
            return false
        end
        for _, c in ipairs(req_caps) do
            local c_low = string.lower(tostring(c or ""))
            if c_low ~= "" and not w_caps[c_low] then
                return false
            end
        end
    end
    return true
end

-- 1. Auto-reclaim expired leases for this queue (preserving affinity vs unconstrained routing)
local expired = redis.call('ZRANGEBYSCORE', leases_key, '-inf', now_ts, 'LIMIT', 0, 20)
for _, task_id in ipairs(expired) do
    local active_key = prefix .. "active:{" .. qname .. "}:" .. task_id
    local task_data = redis.call('GET', active_key)
    redis.call('ZREM', leases_key, task_id)
    redis.call('DEL', active_key)
    if task_data then
        local attempts = tonumber(redis.call('HGET', attempts_key, task_id) or 1)
        if attempts >= max_retries then
            -- Exceeded max retries, move to Dead-Letter Queue
            redis.call('LPUSH', dlq_key, task_data)
            redis.call('HDEL', attempts_key, task_id)
        else
            -- Increment retry count and re-queue at tail of matching queue (LPUSH prevents head-of-line jamming)
            redis.call('HINCRBY', attempts_key, task_id, 1)
            local ok, decoded = pcall(cjson.decode, task_data)
            if ok and has_requires_obj(decoded) then
                redis.call('LPUSH', affinity_key, task_data)
            else
                redis.call('LPUSH', queue_key, task_data)
            end
        end
    end
end

-- 2. Read claiming worker's capability hash (fail closed when required fields are missing)
local w_meta = redis.call('HMGET', prefix .. "agent:" .. agent, 'os', 'arch', 'repo_id', 'capabilities')
local w_os = (w_meta[1] and w_meta[1] ~= false) and w_meta[1] or ""
local w_arch = (w_meta[2] and w_meta[2] ~= false) and w_meta[2] or ""
local w_repo = (w_meta[3] and w_meta[3] ~= false) and w_meta[3] or ""
local w_caps = parse_caps_set(w_meta[4])

-- 3. Scan affinity queue oldest-first (tail of LPUSH list), expiring dead tasks and claiming first match
local task_json = nil
local decoded = nil
local aff_items = redis.call('LRANGE', affinity_key, -scan_limit, -1)
for i = #aff_items, 1, -1 do
    local item = aff_items[i]
    local ok, item_dec = pcall(cjson.decode, item)
    if ok and type(item_dec) == "table" then
        local exp = (item_dec["expires_at"] ~= nil and item_dec["expires_at"] ~= cjson.null) and tonumber(item_dec["expires_at"]) or nil
        if exp and exp > 0 and exp <= now_ts then
            if redis.call('LREM', affinity_key, -1, item) > 0 then
                redis.call('LPUSH', dlq_key, item)
                if item_dec["id"] and item_dec["id"] ~= cjson.null and tostring(item_dec["id"]) ~= "" then
                    redis.call('HDEL', attempts_key, tostring(item_dec["id"]))
                end
            end
        elseif matches_requires(item_dec["requires"], w_os, w_arch, w_repo, w_caps) then
            if redis.call('LREM', affinity_key, -1, item) > 0 then
                task_json = item
                decoded = item_dec
                break
            end
        end
    end
end

-- 4. Fall back to unconstrained queue if no affinity task matched
if not task_json then
    task_json = redis.call('RPOP', queue_key)
    if not task_json then
        return nil
    end
    decoded = cjson.decode(task_json)
end

-- 5. Extract or generate task ID
local task_id = decoded["id"]
if not task_id or task_id == "" then
    task_id = "task_" .. now_ts .. "_" .. tostring(math.random(1000, 9999))
    decoded["id"] = task_id
    task_json = cjson.encode(decoded)
end

-- 6. Set active lease and expiration
local expire_ts = now_ts + lease_sec
local active_key = prefix .. "active:{" .. qname .. "}:" .. task_id
redis.call('SET', active_key, task_json, 'EX', math.max(lease_sec * 4, 300))
redis.call('ZADD', leases_key, expire_ts, task_id)
redis.call('HSETNX', attempts_key, task_id, 1)

return task_json
