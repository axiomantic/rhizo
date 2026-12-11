-- scripts/strand.lua
-- Pure Redis Strand State Management & Three-Key Integration Gate State Machine
-- Invariants:
-- 1. Complete elimination of on-disk .vine.json dependency; Redis is the single source of truth.
-- 2. Strand metadata stored in HASH prefix .. "strand:" .. strand_id
-- 3. Strict lifecycle state machine: PROVISIONED -> SUBMITTED -> (RATIFIED | REJECTED) -> WOVEN
-- 4. Atomic ratification gate:
--    - Enforces independent auditor invariant: auditor_pubkey != author_pubkey (auditor != author)
--    - Enforces auditor liveness: checks active heartbeat lease (heartbeat:<auditor> or agent:<auditor> TTL)
--    - Enforces anti-blink temporal floor: audit review cannot occur faster than minimum temporal duration
--    - Atomic state transition and index set maintenance across states and projects
-- 5. Contract sealing & segment-aware ownership disjointness (epic:<project>:<epic>)
-- 6. Cluster-safe cross-prefix mirroring (disabled when prefix contains a {hash_tag})
--
-- ARGV[1]: prefix (e.g. "rhizo:" or "vine:")
-- ARGV[2]: action ("create", "submit", "ratify", "reject", "weave", "get", "list",
--                  "resolve_path", "update_gate", "prune", "delete", "set_audit_ticket",
--                  "inspect", "seal_epic", "get_epic_seal", "mark_epic_pending", "sync_base")
-- ARGV[3..]: action-specific parameters

local prefix = ARGV[1]
if not prefix or prefix == "" then
    return redis.error_reply("ERR: Missing prefix")
end

local action = string.lower(ARGV[2] or "")
if action == "" then
    return redis.error_reply("ERR: Missing action")
end

-- Virtual / Mock time resolution for deterministic testing and live clusters
local mock_offset = tonumber(redis.call('GET', prefix .. 'mock_time_offset') or 0)
local now = tonumber(redis.call('TIME')[1]) + mock_offset

--------------------------------------------------------------------------------
-- Helpers: Cluster Hash-Tag Detection & Safe Cross-Prefix Mirroring
--------------------------------------------------------------------------------
local function extract_hash_tag(key)
    if not key or key == "" then return nil end
    local open_idx = string.find(key, "{", 1, true)
    if not open_idx then return nil end
    local close_idx = string.find(key, "}", open_idx + 1, true)
    if not close_idx or close_idx == open_idx + 1 then return nil end
    return string.sub(key, open_idx + 1, close_idx - 1)
end

local is_clustered = (extract_hash_tag(prefix) ~= nil)
local is_isolated_test = (string.sub(string.lower(prefix), 1, 5) == "test_")
local can_cross_mirror = (not is_clustered) and (not is_isolated_test)
local mirror_to_vine = can_cross_mirror and (prefix ~= "vine:")
local mirror_to_rhizo = can_cross_mirror and (prefix == "vine:")

local function non_empty(val, default)
    if val and val ~= "" then return val end
    return default
end

local function update_strand_state_for_prefix(pfx, strand_id, old_state, new_state, project)
    if old_state and old_state ~= "" then
        redis.call('SREM', pfx .. "strands:state:" .. string.lower(old_state), strand_id)
    end
    redis.call('SADD', pfx .. "strands:state:" .. string.lower(new_state), strand_id)
    redis.call('SADD', pfx .. "strands", strand_id)
    if project and project ~= "" then
        redis.call('SADD', pfx .. "strands:project:" .. string.lower(project), strand_id)
    end
end

local function update_strand_state(strand_id, old_state, new_state, project)
    update_strand_state_for_prefix(prefix, strand_id, old_state, new_state, project)
end

local function publish_monitor(act, strand_id, project, state)
    redis.call("PUBLISH", prefix .. "events:monitor", cjson.encode({
        domain = "strand",
        action = act,
        id = strand_id,
        project = project or "",
        state = state or ""
    }))
end

local function copy_hash(src_key, dst_key)
    local raw = redis.call('HGETALL', src_key)
    if #raw > 0 then
        for i = 1, #raw, 2 do
            redis.call('HSET', dst_key, raw[i], raw[i + 1])
        end
    end
end

local function mirror_strand_full(src_pfx, dst_pfx, strand_id)
    local src_key = src_pfx .. "strand:" .. strand_id
    local dst_key = dst_pfx .. "strand:" .. strand_id
    copy_hash(src_key, dst_key)
    local meta = redis.call('HMGET', src_key, "state", "project", "strand_path", "machine_id")
    local st = meta[1] or "PROVISIONED"
    local proj = meta[2] or ""
    local sp = meta[3] or ""
    local mid = meta[4] or ""
    update_strand_state_for_prefix(dst_pfx, strand_id, nil, st, proj)
    if sp ~= "" then
        if mid ~= "" then
            redis.call('HSET', dst_pfx .. "strands:by_path", mid .. ":" .. sp, strand_id)
        end
        redis.call('HSET', dst_pfx .. "strands:by_path", sp, strand_id)
    end
end

local function ensure_strand_loaded(strand_id)
    local strand_key = prefix .. "strand:" .. strand_id
    local cur_state = redis.call('HGET', strand_key, "state") or ""
    if cur_state ~= "" then
        return true
    end
    if can_cross_mirror then
        local alt_pfx = (prefix ~= "vine:") and "vine:" or "rhizo:"
        local alt_key = alt_pfx .. "strand:" .. strand_id
        local alt_state = redis.call('HGET', alt_key, "state") or ""
        if alt_state ~= "" then
            local raw = redis.call('HGETALL', alt_key)
            for i = 1, #raw, 2 do
                local k = raw[i]
                local v = raw[i + 1]
                if string.sub(k, 1, 17) == "audit_ticket_hash" then
                    local cur_v = redis.call('HGET', strand_key, k) or ""
                    if cur_v == "" and v ~= "" then
                        redis.call('HSET', strand_key, k, v)
                    end
                else
                    redis.call('HSET', strand_key, k, v)
                end
            end
            local meta = redis.call('HMGET', strand_key, "state", "project", "strand_path", "machine_id")
            local st = meta[1] or "PROVISIONED"
            local proj = meta[2] or ""
            local sp = meta[3] or ""
            local mid = meta[4] or ""
            update_strand_state_for_prefix(prefix, strand_id, nil, st, proj)
            if sp ~= "" then
                if mid ~= "" then
                    redis.call('HSET', prefix .. "strands:by_path", mid .. ":" .. sp, strand_id)
                end
                redis.call('HSET', prefix .. "strands:by_path", sp, strand_id)
            end
            return true
        end
    end
    return false
end

local function sync_alt_ticket_hashes(strand_id, auditor_name)
    if not can_cross_mirror then return end
    local alt_pfx = (prefix ~= "vine:") and "vine:" or "rhizo:"
    local alt_key = alt_pfx .. "strand:" .. strand_id
    if redis.call('EXISTS', alt_key) == 0 then return end
    local strand_key = prefix .. "strand:" .. strand_id
    local scalar = redis.call('HGET', strand_key, "audit_ticket_hash") or ""
    local alt_scalar = redis.call('HGET', alt_key, "audit_ticket_hash") or ""
    if scalar == "" and alt_scalar ~= "" then
        redis.call('HSET', strand_key, "audit_ticket_hash", alt_scalar)
    end
    if auditor_name and auditor_name ~= "" then
        local field = "audit_ticket_hash:" .. string.lower(auditor_name)
        local per = redis.call('HGET', strand_key, field) or ""
        local alt_per = redis.call('HGET', alt_key, field) or ""
        if per == "" and alt_per ~= "" then
            redis.call('HSET', strand_key, field, alt_per)
        end
    end
end

local function get_mirror_target_prefix(strand_id)
    if mirror_to_vine then
        return "vine:"
    elseif mirror_to_rhizo then
        if redis.call('EXISTS', "rhizo:strand:" .. strand_id) == 1 then
            return "rhizo:"
        end
    end
    return nil
end

local function mirror_strand_fields(strand_id, old_state, new_state, project, fields, del_fields)
    local dst_pfx = get_mirror_target_prefix(strand_id)
    if not dst_pfx then return end
    local dst_key = dst_pfx .. "strand:" .. strand_id
    if redis.call('EXISTS', dst_key) == 0 then
        mirror_strand_full(prefix, dst_pfx, strand_id)
        return
    end
    if fields then
        for k, v in pairs(fields) do
            redis.call('HSET', dst_key, k, tostring(v))
        end
    end
    if del_fields then
        for _, dk in ipairs(del_fields) do
            redis.call('HDEL', dst_key, dk)
        end
    end
    if new_state and new_state ~= "" then
        update_strand_state_for_prefix(dst_pfx, strand_id, old_state, new_state, project)
    end
end

--------------------------------------------------------------------------------
-- Helpers: Segment-Aware Path Normalization, Glob Matching & Overlap Checking
--------------------------------------------------------------------------------
local function normalize_rel_path(raw)
    if not raw or raw == "" then return nil end
    local s = string.match(raw, "^%s*(.-)%s*$")
    s = string.gsub(s, "\\", "/")
    if s == "" or string.sub(s, 1, 1) == "/" then return nil end
    if string.match(s, "^[A-Za-z]:") then return nil end
    while string.find(s, "//", 1, true) do
        s = string.gsub(s, "//", "/")
    end
    while string.sub(s, 1, 2) == "./" do
        s = string.sub(s, 3)
    end
    if s == "" or s == "." then return nil end
    local is_dir = (string.sub(s, -1) == "/")
    if is_dir then
        s = string.sub(s, 1, -2)
        if s == "" then return nil end
    end
    local clean_parts = {}
    for seg in string.gmatch(s, "[^/]+") do
        if seg == ".." then return nil end
        if seg ~= "" and seg ~= "." then
            table.insert(clean_parts, seg)
        end
    end
    if #clean_parts == 0 then return nil end
    local joined = table.concat(clean_parts, "/")
    if is_dir then joined = joined .. "/" end
    return joined
end

local function tokenize_pattern(raw)
    local norm = normalize_rel_path(raw)
    if not norm then return nil end
    local is_dir = (string.sub(norm, -1) == "/")
    local body = is_dir and string.sub(norm, 1, -2) or norm
    local segs = {}
    for seg in string.gmatch(body, "[^/]+") do
        if not (seg == "**" and #segs > 0 and segs[#segs] == "**") then
            table.insert(segs, seg)
        end
    end
    if is_dir then
        if #segs > 0 and segs[#segs] == "**" then
            table.remove(segs)
        end
        table.insert(segs, "*")
        table.insert(segs, "**")
    elseif #segs == 1 and segs[1] == "**" then
        segs = {"*", "**"}
    elseif #segs >= 2 and segs[#segs] == "**" then
        segs[#segs] = "*"
        table.insert(segs, "**")
    end
    return segs
end

local function seg_intersect(seg_a, seg_b)
    local m = #seg_a
    local n = #seg_b
    local stride = n + 1
    local memo = {}
    local function solve(i, j)
        local key = i * stride + j
        if memo[key] ~= nil then return memo[key] end
        local ans = false
        local ca = (i <= m) and string.sub(seg_a, i, i) or nil
        local cb = (j <= n) and string.sub(seg_b, j, j) or nil
        if i > m and j > n then
            ans = true
        elseif i <= m and ca == "*" then
            ans = solve(i + 1, j) or (j <= n and solve(i, j + 1))
        elseif j <= n and cb == "*" then
            ans = solve(i, j + 1) or (i <= m and solve(i + 1, j))
        elseif i <= m and j <= n then
            if ca == "?" or cb == "?" or ca == cb then
                ans = solve(i + 1, j + 1)
            end
        end
        memo[key] = ans
        return ans
    end
    return solve(1, 1)
end

local function patterns_overlap(pat_a, pat_b)
    local segs_a = tokenize_pattern(pat_a)
    local segs_b = tokenize_pattern(pat_b)
    if not segs_a or not segs_b then return false end
    local m = #segs_a
    local n = #segs_b
    local stride = n + 1
    local memo = {}
    local function solve(i, j)
        local key = i * stride + j
        if memo[key] ~= nil then return memo[key] end
        local ans = false
        if i > m and j > n then
            ans = true
        elseif i <= m and segs_a[i] == "**" then
            ans = solve(i + 1, j) or (j <= n and solve(i, j + 1))
        elseif j <= n and segs_b[j] == "**" then
            ans = solve(i, j + 1) or (i <= m and solve(i + 1, j))
        elseif i <= m and j <= n and seg_intersect(segs_a[i], segs_b[j]) then
            ans = solve(i + 1, j + 1)
        end
        memo[key] = ans
        return ans
    end
    return solve(1, 1)
end

local function parse_pattern_list(raw)
    if not raw or raw == "" then return {}, nil end
    local s = string.match(raw, "^%s*(.-)%s*$")
    if s == "" then return {}, nil end
    local items = {}
    if string.sub(s, 1, 1) == "[" then
        local ok, decoded = pcall(cjson.decode, s)
        if not ok or type(decoded) ~= "table" then
            return nil, "Invalid JSON array for path pattern list"
        end
        for _, v in ipairs(decoded) do
            table.insert(items, tostring(v))
        end
    else
        for part in string.gmatch(s, "([^,]+)") do
            table.insert(items, part)
        end
    end
    local res = {}
    local seen = {}
    for _, item in ipairs(items) do
        local norm = normalize_rel_path(item)
        if not norm then
            return nil, "Invalid or escaping path pattern: '" .. tostring(item) .. "'"
        end
        if not seen[norm] then
            seen[norm] = true
            table.insert(res, norm)
        end
    end
    return res, nil
end

local function encode_json_array(arr)
    if not arr or #arr == 0 then return "[]" end
    return cjson.encode(arr)
end

local function encode_json_object(tbl)
    if not tbl or next(tbl) == nil then return "{}" end
    return cjson.encode(tbl)
end

local function decode_hash_to_table(raw)
    local strand = {}
    for i = 1, #raw, 2 do
        local k = raw[i]
        local v = raw[i + 1]
        if k == "created_at" or k == "submitted_at" or k == "ratified_at" or k == "rejected_at" or k == "woven_at" then
            strand[k] = tonumber(v) or 0
        else
            strand[k] = v
        end
    end
    return strand
end

local function is_inactive_state(st)
    if not st or st == "" then return false end
    local u = string.upper(st)
    return u == "WOVEN" or u == "MERGED" or u == "WEAVED" or u == "CLOSED" or u == "ABANDONED"
end

--------------------------------------------------------------------------------
-- 1. ACTION: create
-- ARGV[3]: strand_id
-- ARGV[4]: project
-- ARGV[5]: strand_path
-- ARGV[6]: branch
-- ARGV[7]: base_branch
-- ARGV[8]: base_commit
-- ARGV[9]: author / worker
-- ARGV[10]: author_pubkey
-- ARGV[11]: orchestrator
-- ARGV[12]: canonical_repo
-- ARGV[13]: machine_id (optional)
-- ARGV[14]: tool (optional)
-- ARGV[15]: parent_branch (optional)
-- ARGV[16]: intended_merge_base (optional)
-- ARGV[17]: created_by (optional)
-- ARGV[18]: owned_paths (optional JSON array or comma-separated)
-- ARGV[19]: sealed_paths (optional JSON array or comma-separated)
-- ARGV[20]: build_command (optional)
--------------------------------------------------------------------------------
if action == "create" then
    local strand_id = string.lower(ARGV[3] or "")
    if strand_id == "" then
        return redis.error_reply("ERR: Missing strand_id")
    end

    local strand_key = prefix .. "strand:" .. strand_id
    local prev_state = nil
    if redis.call('EXISTS', strand_key) == 1 then
        local current_state = redis.call('HGET', strand_key, "state") or ""
        if current_state ~= "" and current_state ~= "WOVEN" then
            return redis.error_reply("ERR: Strand '" .. strand_id .. "' already exists in state '" .. current_state .. "'")
        end
        if current_state ~= "" then
            prev_state = current_state
        end
    end

    local project = string.lower(ARGV[4] or "")
    local strand_path = ARGV[5] or ""
    local branch = ARGV[6] or ""
    local base_branch = non_empty(ARGV[7], "main")
    local base_commit = ARGV[8] or ""
    local author = ARGV[9] or ""
    local author_pubkey = non_empty(ARGV[10], author)
    local orchestrator = ARGV[11] or ""
    local canonical_repo = ARGV[12] or ""
    local machine_id = ARGV[13] or ""
    local tool = non_empty(ARGV[14], "git-worktree")
    local parent_branch = non_empty(ARGV[15], base_branch)
    local intended_merge_base = non_empty(ARGV[16], base_commit)
    local created_by = non_empty(ARGV[17], orchestrator)
    local owned_raw = ARGV[18] or ""
    local sealed_raw = ARGV[19] or ""
    local build_command = ARGV[20] or ""

    local owned_list, owned_err = parse_pattern_list(owned_raw)
    if not owned_list then
        return redis.error_reply("ERR: " .. owned_err)
    end
    local sealed_list, sealed_err = parse_pattern_list(sealed_raw)
    if not sealed_list then
        return redis.error_reply("ERR: " .. sealed_err)
    end

    -- Enforce pairwise ownership disjointness against active siblings on same parent_branch
    if #owned_list > 0 then
        local candidate_prefixes = { prefix }
        if mirror_to_vine and prefix == "rhizo:" then
            table.insert(candidate_prefixes, "vine:")
        elseif mirror_to_rhizo then
            table.insert(candidate_prefixes, "rhizo:")
        end
        local checked_sids = {}
        for _, pfx in ipairs(candidate_prefixes) do
            local sids = redis.call('SMEMBERS', pfx .. "strands")
            for _, sid in ipairs(sids) do
                local sid_low = string.lower(sid)
                if sid_low ~= strand_id and not checked_sids[sid_low] then
                    checked_sids[sid_low] = true
                    local sk = pfx .. "strand:" .. sid_low
                    if redis.call('EXISTS', sk) == 1 then
                        local smeta = redis.call('HMGET', sk, "state", "parent_branch", "base_branch", "project", "canonical_repo", "owned_paths")
                        local sst = smeta[1] or ""
                        if not is_inactive_state(sst) then
                            local sparent = non_empty(smeta[2], smeta[3] or "main")
                            local sproj = string.lower(smeta[4] or "")
                            local scanon = smeta[5] or ""
                            local same_repo = false
                            if canonical_repo ~= "" and scanon ~= "" then
                                same_repo = (scanon == canonical_repo)
                            else
                                same_repo = (sproj == project)
                            end
                            if same_repo and sparent == parent_branch and smeta[6] and smeta[6] ~= "" then
                                local sib_owned = parse_pattern_list(smeta[6])
                                if sib_owned and #sib_owned > 0 then
                                    for _, p1 in ipairs(owned_list) do
                                        for _, p2 in ipairs(sib_owned) do
                                            if patterns_overlap(p1, p2) then
                                                return redis.error_reply("ERR: Ownership overlap on parent_branch '" .. parent_branch .. "' with active strand '" .. sid_low .. "': '" .. p1 .. "' overlaps '" .. p2 .. "'")
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    local owned_json = encode_json_array(owned_list)
    local sealed_json = encode_json_array(sealed_list)

    redis.call('HSET', strand_key,
        "id", strand_id,
        "task_id", strand_id,
        "project", project,
        "strand_path", strand_path,
        "branch", branch,
        "base_branch", base_branch,
        "parent_branch", parent_branch,
        "base_commit", base_commit,
        "intended_merge_base", intended_merge_base,
        "author", author,
        "author_pubkey", author_pubkey,
        "worker", author,
        "orchestrator", orchestrator,
        "created_by", created_by,
        "canonical_repo", canonical_repo,
        "machine_id", machine_id,
        "tool", tool,
        "owned_paths", owned_json,
        "sealed_paths", sealed_json,
        "build_command", build_command,
        "custom_test_used", "false",
        "state", "PROVISIONED",
        "status", "PROVISIONED",
        "lifecycle_state", "PROVISIONED",
        "created_at", tostring(now),
        "submitted_at", "0",
        "ratified_at", "0",
        "rejected_at", "0",
        "woven_at", "0",
        "gate_token", "",
        "audit_token", "",
        "auditor", "",
        "auditor_pubkey", "",
        "rejection_reason", "",
        "notes", "",
        "audit_ticket_hash", ""
    )

    if strand_path and strand_path ~= "" then
        if machine_id and machine_id ~= "" then
            redis.call('HSET', prefix .. "strands:by_path", machine_id .. ":" .. strand_path, strand_id)
        end
        redis.call('HSET', prefix .. "strands:by_path", strand_path, strand_id)
    end

    update_strand_state(strand_id, prev_state, "PROVISIONED", project)

    if mirror_to_vine then
        mirror_strand_full(prefix, "vine:", strand_id)
    elseif mirror_to_rhizo and redis.call('EXISTS', "rhizo:strand:" .. strand_id) == 1 then
        mirror_strand_full(prefix, "rhizo:", strand_id)
    end

    publish_monitor("create", strand_id, project, "PROVISIONED")

    return cjson.encode({
        status = "OK",
        id = strand_id,
        task_id = strand_id,
        project = project,
        state = "PROVISIONED",
        lifecycle_state = "PROVISIONED",
        strand_path = strand_path,
        branch = branch,
        parent_branch = parent_branch,
        base_commit = base_commit,
        author = author,
        author_pubkey = author_pubkey,
        machine_id = machine_id,
        tool = tool,
        owned_paths = owned_json,
        sealed_paths = sealed_json,
        build_command = build_command,
        created_at = now
    })

--------------------------------------------------------------------------------
-- 2. ACTION: submit
-- ARGV[3]: strand_id
-- ARGV[4]: gate_token (Keys 1 & 2 verification token)
-- ARGV[5]: author / worker (optional, update if provided)
-- ARGV[6]: author_pubkey (optional, update if provided)
-- ARGV[7]: merge_tree_sha / head_commit (optional)
-- ARGV[8]: head_commit (optional)
-- ARGV[9]: is_skeleton (optional)
-- ARGV[10]: custom_test_used (optional)
-- ARGV[11]: build_command (optional)
--------------------------------------------------------------------------------
elseif action == "submit" then
    local strand_id = string.lower(ARGV[3] or "")
    if strand_id == "" then
        return redis.error_reply("ERR: Missing strand_id")
    end

    if not ensure_strand_loaded(strand_id) then
        return redis.error_reply("ERR: Strand '" .. strand_id .. "' does not exist")
    end
    local strand_key = prefix .. "strand:" .. strand_id

    local meta = redis.call('HMGET', strand_key, "state", "project", "author", "author_pubkey")
    local old_state = meta[1] or ""
    local project = meta[2] or ""
    local curr_author = meta[3] or ""
    local curr_author_pubkey = meta[4] or ""

    if old_state == "SUBMITTED" then
        return redis.error_reply("ERR: Strand '" .. strand_id .. "' is already in SUBMITTED state")
    elseif old_state == "RATIFIED" then
        return redis.error_reply("ERR: Strand '" .. strand_id .. "' is already RATIFIED; cannot re-submit")
    elseif old_state == "WOVEN" then
        return redis.error_reply("ERR: Strand '" .. strand_id .. "' is already WOVEN")
    end

    local gate_token = ARGV[4] or ""
    if gate_token == "" then
        return redis.error_reply("ERR: Missing gate_token from Key 1 and Key 2 verification")
    end

    local author = (ARGV[5] and ARGV[5] ~= "") and ARGV[5] or curr_author
    local author_pubkey = (ARGV[6] and ARGV[6] ~= "") and ARGV[6] or (author ~= "" and author or curr_author_pubkey)
    local merge_tree_sha = ARGV[7] or ""
    local head_commit = (ARGV[8] and ARGV[8] ~= "") and ARGV[8] or merge_tree_sha

    redis.call('HSET', strand_key,
        "gate_token", gate_token,
        "state", "SUBMITTED",
        "status", "READY_FOR_AUDIT",
        "lifecycle_state", "SUBMITTED",
        "submitted_at", tostring(now),
        "audit_ticket_hash", "",
        "inspected_tree_sha", "",
        "author", author,
        "author_pubkey", author_pubkey
    )
    redis.call('HDEL', strand_key, "last_gate_error")

    local mirror_fields = {
        gate_token = gate_token,
        state = "SUBMITTED",
        status = "READY_FOR_AUDIT",
        lifecycle_state = "SUBMITTED",
        submitted_at = tostring(now),
        audit_ticket_hash = "",
        inspected_tree_sha = "",
        author = author,
        author_pubkey = author_pubkey
    }

    local is_skeleton = ARGV[9] or ""
    if is_skeleton == "1" or string.lower(is_skeleton) == "true" then
        redis.call('HSET', strand_key, "is_skeleton", "true")
        mirror_fields["is_skeleton"] = "true"
    elseif is_skeleton == "0" or string.lower(is_skeleton) == "false" then
        redis.call('HSET', strand_key, "is_skeleton", "false")
        mirror_fields["is_skeleton"] = "false"
    end
    local custom_test_used = ARGV[10] or ""
    if custom_test_used == "1" or string.lower(custom_test_used) == "true" then
        redis.call('HSET', strand_key, "custom_test_used", "true")
        mirror_fields["custom_test_used"] = "true"
    elseif custom_test_used == "0" or string.lower(custom_test_used) == "false" then
        redis.call('HSET', strand_key, "custom_test_used", "false")
        mirror_fields["custom_test_used"] = "false"
    end
    local build_cmd = ARGV[11] or ""
    if build_cmd ~= "" then
        redis.call('HSET', strand_key, "build_command", build_cmd)
        mirror_fields["build_command"] = build_cmd
    end
    if merge_tree_sha ~= "" then
        redis.call('HSET', strand_key, "merge_tree_sha", merge_tree_sha)
        mirror_fields["merge_tree_sha"] = merge_tree_sha
    end
    if head_commit ~= "" then
        redis.call('HSET', strand_key, "head_commit", head_commit)
        mirror_fields["head_commit"] = head_commit
    end

    update_strand_state(strand_id, old_state, "SUBMITTED", project)
    mirror_strand_fields(strand_id, old_state, "SUBMITTED", project, mirror_fields, {"last_gate_error"})

    publish_monitor("submit", strand_id, project, "SUBMITTED")

    return cjson.encode({
        status = "OK",
        id = strand_id,
        state = "SUBMITTED",
        lifecycle_state = "SUBMITTED",
        gate_token = gate_token,
        submitted_at = now,
        author = author,
        author_pubkey = author_pubkey
    })

--------------------------------------------------------------------------------
-- 3. ACTION: ratify
-- Invariants enforced atomically:
--   1. auditor_pubkey != author_pubkey (auditor != author; self-ratification prohibited)
--   2. active heartbeat lease check for auditor
--   3. anti-blink temporal floor check: now - submitted_at >= anti_blink_floor
--   4. atomic transition to RATIFIED and index set update
--
-- ARGV[3]: strand_id
-- ARGV[4]: auditor_pubkey
-- ARGV[5]: auditor_name
-- ARGV[6]: audit_token
-- ARGV[7]: notes / findings
-- ARGV[8]: anti_blink_floor (default 0)
-- ARGV[9]: ticket_hash (optional delivery ticket hash)
-- ARGV[10]: force ("1" or "true")
--------------------------------------------------------------------------------
elseif action == "ratify" then
    local strand_id = string.lower(ARGV[3] or "")
    if strand_id == "" then
        return redis.error_reply("ERR: Missing strand_id")
    end

    if not ensure_strand_loaded(strand_id) then
        return redis.error_reply("ERR: Strand '" .. strand_id .. "' does not exist")
    end
    local strand_key = prefix .. "strand:" .. strand_id

    local meta = redis.call('HMGET', strand_key, "state", "project", "author", "author_pubkey", "submitted_at")
    local current_state = meta[1] or ""
    local project = meta[2] or ""
    local author = meta[3] or ""
    local author_pubkey = meta[4] or ""
    local submitted_at = tonumber(meta[5] or 0) or 0

    if current_state ~= "SUBMITTED" and current_state ~= "GATE_PASSED" and current_state ~= "RATIFIED" then
        return redis.error_reply("ERR: Strand '" .. strand_id .. "' must be in SUBMITTED state to ratify (current state: " .. current_state .. ")")
    end

    local auditor_pubkey = ARGV[4] or ""
    if auditor_pubkey == "" then
        return redis.error_reply("ERR: Missing auditor_pubkey for Key 3 ratification")
    end

    local auditor_name = ARGV[5] or auditor_pubkey
    local audit_token = ARGV[6] or ""
    if audit_token == "" then
        return redis.error_reply("ERR: Missing audit_token for Key 3 ratification")
    end
    local notes = ARGV[7] or ""
    local anti_blink_floor = tonumber(ARGV[8] or 0) or 0
    local ticket_hash = ARGV[9] or ""

    sync_alt_ticket_hashes(strand_id, auditor_name)

    -- INVARIANT 0: Delivery Ticket Verification (Mandatory; --force cannot bypass ticket verification)
    local per_auditor_hash = redis.call('HGET', strand_key, "audit_ticket_hash:" .. string.lower(auditor_name)) or ""
    local recorded_ticket_hash = redis.call('HGET', strand_key, "audit_ticket_hash") or ""
    if per_auditor_hash ~= "" or recorded_ticket_hash ~= "" then
        local match_per = (per_auditor_hash ~= "" and ticket_hash ~= "" and string.lower(ticket_hash) == string.lower(per_auditor_hash))
        local match_rec = (recorded_ticket_hash ~= "" and ticket_hash ~= "" and string.lower(ticket_hash) == string.lower(recorded_ticket_hash))
        if ticket_hash == "" or not (match_per or match_rec) then
            return redis.error_reply("ERR: Audit ticket violation: Missing or invalid --ticket <hex> from rhizo listen delivery.")
        end
    elseif ticket_hash ~= "" then
        return redis.error_reply("ERR: Audit ticket violation: Missing or invalid --ticket <hex> from rhizo listen delivery.")
    end

    -- INVARIANT 0B: Mandatory Pre-Approval Inspection (vine audit inspect)
    local merge_tree_sha = redis.call('HGET', strand_key, "merge_tree_sha") or ""
    local inspected_tree_sha = redis.call('HGET', strand_key, "inspected_tree_sha") or ""
    if merge_tree_sha ~= "" and (inspected_tree_sha == "" or string.lower(inspected_tree_sha) ~= string.lower(merge_tree_sha)) then
        return redis.error_reply("ERR: Audit inspection violation: Strand has not been inspected at current merge_tree_sha (" .. merge_tree_sha .. "). Run 'vine audit inspect " .. strand_id .. "' before approving.")
    end

    -- INVARIANT 1: Independent Auditor (auditor_pubkey != author_pubkey)
    if author_pubkey ~= "" and string.lower(auditor_pubkey) == string.lower(author_pubkey) then
        return redis.error_reply("ERR: Independent auditor required: auditor_pubkey cannot match author_pubkey (self-ratification prohibited)")
    end
    if author ~= "" and string.lower(auditor_name) == string.lower(author) then
        return redis.error_reply("ERR: Independent auditor required: auditor cannot match author (self-ratification prohibited)")
    end

    -- INVARIANT 2: Active Heartbeat Lease Check (only if cluster is active)
    local auditor_norm = string.lower(auditor_name)
    local hb_key = prefix .. "heartbeat:" .. auditor_norm
    local hb_exists = redis.call('EXISTS', hb_key)
    if hb_exists == 0 then
        local agent_meta = redis.call('HMGET', prefix .. "agent:" .. auditor_norm, "last_seen", "heartbeat_ttl")
        local last_seen = tonumber(agent_meta[1] or 0) or 0
        local hb_ttl = tonumber(agent_meta[2] or 150) or 150
        local cluster_active = redis.call('EXISTS', prefix .. "agents")
        if cluster_active == 1 and (last_seen == 0 or (now - last_seen) > hb_ttl) then
            return redis.error_reply("ERR: Auditor '" .. auditor_name .. "' does not hold an active heartbeat lease")
        end
    end

    -- INVARIANT 3: Anti-Blink Temporal Floor Check
    local elapsed = now - submitted_at
    if anti_blink_floor > 0 and elapsed < anti_blink_floor then
        return redis.error_reply("ERR: Anti-blink temporal floor violation: audit duration " .. elapsed .. "s is below minimum required " .. anti_blink_floor .. "s")
    end

    -- INVARIANT 4: Atomic State Transition & Index Set Maintenance
    redis.call('HSET', strand_key,
        "state", "RATIFIED",
        "status", "AUDIT_RATIFIED",
        "lifecycle_state", "RATIFIED",
        "ratified_at", tostring(now),
        "auditor", auditor_name,
        "auditor_pubkey", auditor_pubkey,
        "audit_token", audit_token,
        "audit_ticket_hash", "",
        "notes", notes
    )

    update_strand_state(strand_id, current_state, "RATIFIED", project)
    mirror_strand_fields(strand_id, current_state, "RATIFIED", project, {
        state = "RATIFIED",
        status = "AUDIT_RATIFIED",
        lifecycle_state = "RATIFIED",
        ratified_at = tostring(now),
        auditor = auditor_name,
        auditor_pubkey = auditor_pubkey,
        audit_token = audit_token,
        audit_ticket_hash = "",
        notes = notes
    }, nil)

    publish_monitor("ratify", strand_id, project, "RATIFIED")

    return cjson.encode({
        status = "OK",
        id = strand_id,
        state = "RATIFIED",
        lifecycle_state = "RATIFIED",
        ratified_at = now,
        auditor = auditor_name,
        auditor_pubkey = auditor_pubkey,
        audit_token = audit_token,
        audit_duration = elapsed
    })

--------------------------------------------------------------------------------
-- 4. ACTION: reject
--------------------------------------------------------------------------------
elseif action == "reject" then
    local strand_id = string.lower(ARGV[3] or "")
    if strand_id == "" then
        return redis.error_reply("ERR: Missing strand_id")
    end

    if not ensure_strand_loaded(strand_id) then
        return redis.error_reply("ERR: Strand '" .. strand_id .. "' does not exist")
    end
    local strand_key = prefix .. "strand:" .. strand_id

    local meta = redis.call('HMGET', strand_key, "state", "project", "author", "author_pubkey")
    local current_state = meta[1] or ""
    local project = meta[2] or ""
    local author_pubkey = meta[4] or ""

    if current_state ~= "SUBMITTED" and current_state ~= "GATE_PASSED" and current_state ~= "REJECTED" then
        return redis.error_reply("ERR: Strand '" .. strand_id .. "' must be in SUBMITTED state to reject (current state: " .. current_state .. ")")
    end

    local auditor_pubkey = ARGV[4] or ""
    local auditor_name = ARGV[5] or auditor_pubkey
    local reason = ARGV[6] or ""
    if reason == "" then
        return redis.error_reply("ERR: Missing rejection defect reason")
    end
    local notes = ARGV[7] or ""
    local ticket_hash = ARGV[8] or ""
    local force = (ARGV[9] == "1" or string.lower(ARGV[9] or "") == "true")

    sync_alt_ticket_hashes(strand_id, auditor_name)

    local per_auditor_hash = redis.call('HGET', strand_key, "audit_ticket_hash:" .. string.lower(auditor_name)) or ""
    local recorded_ticket_hash = redis.call('HGET', strand_key, "audit_ticket_hash") or ""
    if not force then
        if per_auditor_hash ~= "" or recorded_ticket_hash ~= "" then
            local match_per = (per_auditor_hash ~= "" and ticket_hash ~= "" and string.lower(ticket_hash) == string.lower(per_auditor_hash))
            local match_rec = (recorded_ticket_hash ~= "" and ticket_hash ~= "" and string.lower(ticket_hash) == string.lower(recorded_ticket_hash))
            if ticket_hash == "" or not (match_per or match_rec) then
                return redis.error_reply("ERR: Audit ticket violation: Missing or invalid --ticket <hex> from rhizo listen delivery.")
            end
        elseif ticket_hash ~= "" then
            return redis.error_reply("ERR: Audit ticket violation: Missing or invalid --ticket <hex> from rhizo listen delivery.")
        end
    end

    if author_pubkey ~= "" and string.lower(auditor_pubkey) == string.lower(author_pubkey) then
        return redis.error_reply("ERR: Independent auditor required: auditor_pubkey cannot match author_pubkey")
    end

    redis.call('HSET', strand_key,
        "state", "REJECTED",
        "status", "AUDIT_REJECTED",
        "lifecycle_state", "REJECTED",
        "rejected_at", tostring(now),
        "auditor", auditor_name,
        "auditor_pubkey", auditor_pubkey,
        "rejection_reason", reason,
        "audit_ticket_hash", "",
        "notes", notes
    )

    update_strand_state(strand_id, current_state, "REJECTED", project)
    mirror_strand_fields(strand_id, current_state, "REJECTED", project, {
        state = "REJECTED",
        status = "AUDIT_REJECTED",
        lifecycle_state = "REJECTED",
        rejected_at = tostring(now),
        auditor = auditor_name,
        auditor_pubkey = auditor_pubkey,
        rejection_reason = reason,
        audit_ticket_hash = "",
        notes = notes
    }, nil)

    publish_monitor("reject", strand_id, project, "REJECTED")

    return cjson.encode({
        status = "OK",
        id = strand_id,
        state = "REJECTED",
        lifecycle_state = "REJECTED",
        rejected_at = now,
        auditor = auditor_name,
        rejection_reason = reason
    })

--------------------------------------------------------------------------------
-- 5. ACTION: weave
--------------------------------------------------------------------------------
elseif action == "weave" then
    local strand_id = string.lower(ARGV[3] or "")
    if strand_id == "" then
        return redis.error_reply("ERR: Missing strand_id")
    end

    if not ensure_strand_loaded(strand_id) then
        return redis.error_reply("ERR: Strand '" .. strand_id .. "' does not exist")
    end
    local strand_key = prefix .. "strand:" .. strand_id

    local meta = redis.call('HMGET', strand_key, "state", "project")
    local current_state = meta[1] or ""
    local project = meta[2] or ""

    local allow_unaudited = (ARGV[6] == "1" or string.lower(ARGV[6] or "") == "true")
    if current_state ~= "RATIFIED" and not (allow_unaudited and (current_state == "GATE_PASSED" or current_state == "SUBMITTED")) then
        return redis.error_reply("ERR: Cannot weave unratified strand '" .. strand_id .. "' (current state: " .. current_state .. ", required: RATIFIED)")
    end

    local merge_commit = ARGV[4] or ""
    local by_agent = ARGV[5] or ""

    local old_path = redis.call('HGET', strand_key, "strand_path") or ""
    local old_mach = redis.call('HGET', strand_key, "machine_id") or ""
    if old_path ~= "" then
        if old_mach ~= "" then
            redis.call('HDEL', prefix .. "strands:by_path", old_mach .. ":" .. old_path)
        end
        redis.call('HDEL', prefix .. "strands:by_path", old_path)
    end

    redis.call('HSET', strand_key,
        "state", "WOVEN",
        "status", "WOVEN",
        "lifecycle_state", "WOVEN",
        "woven_at", tostring(now),
        "merge_commit", merge_commit,
        "woven_by", by_agent
    )

    update_strand_state(strand_id, current_state, "WOVEN", project)

    local dst_pfx = get_mirror_target_prefix(strand_id)
    if dst_pfx then
        if old_path ~= "" then
            if old_mach ~= "" then
                redis.call('HDEL', dst_pfx .. "strands:by_path", old_mach .. ":" .. old_path)
            end
            redis.call('HDEL', dst_pfx .. "strands:by_path", old_path)
        end
        mirror_strand_fields(strand_id, current_state, "WOVEN", project, {
            state = "WOVEN",
            status = "WOVEN",
            lifecycle_state = "WOVEN",
            woven_at = tostring(now),
            merge_commit = merge_commit,
            woven_by = by_agent
        }, nil)
    end

    publish_monitor("weave", strand_id, project, "WOVEN")

    return cjson.encode({
        status = "OK",
        id = strand_id,
        state = "WOVEN",
        lifecycle_state = "WOVEN",
        woven_at = now,
        merge_commit = merge_commit,
        woven_by = by_agent
    })

--------------------------------------------------------------------------------
-- 6. ACTION: get
--------------------------------------------------------------------------------
elseif action == "get" then
    local query = ARGV[3] or ""
    if query == "" then
        return redis.error_reply("ERR: Missing strand_id")
    end

    local strand_id = string.lower(query)
    local strand_key = prefix .. "strand:" .. strand_id
    if redis.call('EXISTS', strand_key) == 0 then
        local sid = redis.call('HGET', prefix .. "strands:by_path", query)
        if sid and sid ~= "" then
            strand_id = string.lower(sid)
            strand_key = prefix .. "strand:" .. strand_id
        end
    end

    if (redis.call('HGET', strand_key, "state") or "") == "" and can_cross_mirror then
        local alt_pfx = (prefix ~= "vine:") and "vine:" or "rhizo:"
        local alt_key = alt_pfx .. "strand:" .. strand_id
        if (redis.call('HGET', alt_key, "state") or "") == "" then
            local sid = redis.call('HGET', alt_pfx .. "strands:by_path", query)
            if sid and sid ~= "" then
                strand_id = string.lower(sid)
                alt_key = alt_pfx .. "strand:" .. strand_id
                strand_key = prefix .. "strand:" .. strand_id
            end
        end
        if (redis.call('HGET', alt_key, "state") or "") ~= "" then
            ensure_strand_loaded(strand_id)
        end
    end

    if (redis.call('HGET', strand_key, "state") or "") == "" then
        return redis.error_reply("ERR: Strand '" .. query .. "' does not exist")
    end

    local raw = redis.call('HGETALL', strand_key)
    local strand = decode_hash_to_table(raw)

    return cjson.encode({
        status = "OK",
        strand = strand
    })

--------------------------------------------------------------------------------
-- 7. ACTION: list
--------------------------------------------------------------------------------
elseif action == "list" then
    local state_filter = string.lower(ARGV[3] or "")
    local project_filter = string.lower(ARGV[4] or "")

    local target_set
    if state_filter ~= "" and state_filter ~= "*" then
        target_set = prefix .. "strands:state:" .. state_filter
    elseif project_filter ~= "" and project_filter ~= "*" then
        target_set = prefix .. "strands:project:" .. project_filter
    else
        target_set = prefix .. "strands"
    end

    local ids = redis.call('SMEMBERS', target_set)
    local strands = {}

    for _, sid in ipairs(ids) do
        local strand_key = prefix .. "strand:" .. sid
        if (redis.call('HGET', strand_key, "state") or "") ~= "" then
            local raw = redis.call('HGETALL', strand_key)
            local s = decode_hash_to_table(raw)
            if project_filter == "" or project_filter == "*" or string.lower(s.project or "") == project_filter then
                table.insert(strands, s)
            end
        end
    end

    if #strands == 0 then
        return '{"status":"OK","count":0,"strands":[]}'
    end

    return cjson.encode({
        status = "OK",
        count = #strands,
        strands = strands
    })

--------------------------------------------------------------------------------
-- 8. ACTION: resolve_path
--------------------------------------------------------------------------------
elseif action == "resolve_path" then
    local path = ARGV[3] or ""
    local machine_id = ARGV[4] or ""
    if path == "" then
        return redis.error_reply("ERR: Missing path")
    end

    local strand_id = nil
    if machine_id ~= "" then
        strand_id = redis.call('HGET', prefix .. "strands:by_path", machine_id .. ":" .. path)
    end
    if not strand_id or strand_id == "" then
        strand_id = redis.call('HGET', prefix .. "strands:by_path", path)
    end

    if (not strand_id or strand_id == "") and can_cross_mirror then
        local alt_pfx = (prefix ~= "vine:") and "vine:" or "rhizo:"
        if machine_id ~= "" then
            strand_id = redis.call('HGET', alt_pfx .. "strands:by_path", machine_id .. ":" .. path)
        end
        if not strand_id or strand_id == "" then
            strand_id = redis.call('HGET', alt_pfx .. "strands:by_path", path)
        end
        if strand_id and strand_id ~= "" then
            local sid_low = string.lower(strand_id)
            local alt_key = alt_pfx .. "strand:" .. sid_low
            if (redis.call('HGET', alt_key, "state") or "") ~= "" then
                ensure_strand_loaded(sid_low)
            end
        end
    end

    if not strand_id or strand_id == "" then
        return cjson.encode({ status = "NOT_FOUND", path = path })
    end

    local strand_key = prefix .. "strand:" .. string.lower(strand_id)
    if not ensure_strand_loaded(string.lower(strand_id)) then
        return cjson.encode({ status = "NOT_FOUND", id = strand_id, path = path })
    end

    local raw = redis.call('HGETALL', strand_key)
    local strand = decode_hash_to_table(raw)

    return cjson.encode({
        status = "OK",
        id = strand_id,
        strand = strand
    })

--------------------------------------------------------------------------------
-- 9. ACTION: update_gate
--------------------------------------------------------------------------------
elseif action == "update_gate" then
    local strand_id = string.lower(ARGV[3] or "")
    if strand_id == "" then
        return redis.error_reply("ERR: Missing strand_id")
    end

    if not ensure_strand_loaded(strand_id) then
        return redis.error_reply("ERR: Strand '" .. strand_id .. "' does not exist")
    end
    local strand_key = prefix .. "strand:" .. strand_id

    local new_state = ARGV[4] or "GATE_PASSED"
    local gate_token = ARGV[5] or ""
    local merge_tree_sha = ARGV[6] or ""
    local test_output_hash = ARGV[7] or ""

    local meta = redis.call('HMGET', strand_key, "state", "project")
    local old_state = meta[1] or ""
    local project = meta[2] or ""

    local status_val = new_state
    if new_state == "GATE_PASSED" then
        status_val = "READY_FOR_WEAVE"
    elseif new_state == "SUBMITTED" then
        status_val = "READY_FOR_AUDIT"
    elseif new_state == "RATIFIED" then
        status_val = "AUDIT_RATIFIED"
    end

    redis.call('HSET', strand_key,
        "state", new_state,
        "status", status_val,
        "lifecycle_state", new_state,
        "verified_at", tostring(now)
    )
    local mirror_fields = {
        state = new_state,
        status = status_val,
        lifecycle_state = new_state,
        verified_at = tostring(now)
    }
    if gate_token ~= "" then
        redis.call('HSET', strand_key, "gate_token", gate_token)
        mirror_fields["gate_token"] = gate_token
    end
    if merge_tree_sha ~= "" then
        redis.call('HSET', strand_key, "merge_tree_sha", merge_tree_sha)
        mirror_fields["merge_tree_sha"] = merge_tree_sha
    end
    if test_output_hash ~= "" then
        redis.call('HSET', strand_key, "test_output_hash", test_output_hash)
        mirror_fields["test_output_hash"] = test_output_hash
    end

    local del_fields = nil
    if new_state == "GATE_PASSED" or new_state == "RATIFIED" then
        redis.call('HDEL', strand_key, "last_gate_error")
        del_fields = {"last_gate_error"}
    end

    local extra_json = ARGV[8] or ""
    if extra_json ~= "" then
        pcall(function()
            local extra = cjson.decode(extra_json)
            if type(extra) == "table" then
                for ek, ev in pairs(extra) do
                    redis.call('HSET', strand_key, ek, tostring(ev))
                    mirror_fields[ek] = tostring(ev)
                end
            end
        end)
    end

    update_strand_state(strand_id, old_state, new_state, project)
    mirror_strand_fields(strand_id, old_state, new_state, project, mirror_fields, del_fields)

    publish_monitor("update_gate", strand_id, project, new_state)

    return cjson.encode({
        status = "OK",
        id = strand_id,
        state = new_state,
        gate_token = gate_token,
        merge_tree_sha = merge_tree_sha
    })

--------------------------------------------------------------------------------
-- 10. ACTION: prune / delete
--------------------------------------------------------------------------------
elseif action == "prune" or action == "delete" then
    local strand_id = string.lower(ARGV[3] or "")
    if strand_id == "" then
        return redis.error_reply("ERR: Missing strand_id")
    end

    local function prune_for_prefix(pfx)
        local sk = pfx .. "strand:" .. strand_id
        if redis.call('EXISTS', sk) == 0 then
            return false, ""
        end
        local meta = redis.call('HMGET', sk, "state", "project", "strand_path", "machine_id")
        local old_state = meta[1] or ""
        local project = meta[2] or ""
        local old_path = meta[3] or ""
        local old_mach = meta[4] or ""
        if old_state ~= "" then
            redis.call('SREM', pfx .. "strands:state:" .. string.lower(old_state), strand_id)
        end
        redis.call('SREM', pfx .. "strands", strand_id)
        if project ~= "" then
            redis.call('SREM', pfx .. "strands:project:" .. string.lower(project), strand_id)
        end
        if old_path ~= "" then
            if old_mach ~= "" then
                redis.call('HDEL', pfx .. "strands:by_path", old_mach .. ":" .. old_path)
            end
            redis.call('HDEL', pfx .. "strands:by_path", old_path)
        end
        redis.call('DEL', sk)
        return true, project
    end

    local found, pruned_project = prune_for_prefix(prefix)
    if mirror_to_vine then
        local _, mp = prune_for_prefix("vine:")
        if pruned_project == "" then pruned_project = mp end
    elseif mirror_to_rhizo then
        local _, mp = prune_for_prefix("rhizo:")
        if pruned_project == "" then pruned_project = mp end
    end

    if not found then
        return cjson.encode({ status = "NOT_FOUND", id = strand_id })
    end

    publish_monitor("prune", strand_id, pruned_project, "PRUNED")

    return cjson.encode({
        status = "OK",
        id = strand_id,
        action = "pruned"
    })

--------------------------------------------------------------------------------
-- 11. ACTION: set_audit_ticket
--------------------------------------------------------------------------------
elseif action == "set_audit_ticket" then
    local strand_id = string.lower(ARGV[3] or "")
    if strand_id == "" then
        return redis.error_reply("ERR: Missing strand_id")
    end

    local ticket_hash = ARGV[4] or ""
    local auditor_name = ARGV[5] or ""
    if not ensure_strand_loaded(strand_id) then
        return redis.error_reply("ERR: Strand '" .. strand_id .. "' does not exist")
    end
    local strand_key = prefix .. "strand:" .. strand_id

    redis.call('HSET', strand_key, "audit_ticket_hash", ticket_hash)
    local mirror_fields = { audit_ticket_hash = ticket_hash }
    if auditor_name ~= "" then
        local field = "audit_ticket_hash:" .. string.lower(auditor_name)
        redis.call('HSET', strand_key, field, ticket_hash)
        mirror_fields[field] = ticket_hash
    end
    mirror_strand_fields(strand_id, nil, nil, nil, mirror_fields, nil)

    return cjson.encode({
        status = "OK",
        id = strand_id,
        audit_ticket_hash = ticket_hash
    })

--------------------------------------------------------------------------------
-- 12. ACTION: inspect
--------------------------------------------------------------------------------
elseif action == "inspect" then
    local strand_id = string.lower(ARGV[3] or "")
    if strand_id == "" then
        return redis.error_reply("ERR: Missing strand_id")
    end

    local strand_key = prefix .. "strand:" .. strand_id
    if redis.call('EXISTS', strand_key) == 0 then
        local sid = redis.call('HGET', prefix .. "strands:by_path", ARGV[3] or "")
        if sid and sid ~= "" then
            strand_id = string.lower(sid)
            strand_key = prefix .. "strand:" .. strand_id
        end
    end

    if not ensure_strand_loaded(strand_id) then
        return redis.error_reply("ERR: Strand '" .. strand_id .. "' does not exist")
    end

    local inspected_tree_sha = ARGV[4] or ""
    if inspected_tree_sha == "" then
        inspected_tree_sha = redis.call('HGET', strand_key, "merge_tree_sha") or ""
    end

    local meta = redis.call('HMGET', strand_key, "state", "project")
    redis.call('HSET', strand_key,
        "inspected_tree_sha", inspected_tree_sha,
        "inspected_at", tostring(now)
    )
    mirror_strand_fields(strand_id, nil, nil, nil, {
        inspected_tree_sha = inspected_tree_sha,
        inspected_at = tostring(now)
    }, nil)

    publish_monitor("inspect", strand_id, meta[2] or "", meta[1] or "")

    return cjson.encode({
        status = "OK",
        id = strand_id,
        inspected_tree_sha = inspected_tree_sha,
        inspected_at = now
    })

--------------------------------------------------------------------------------
-- 13. ACTION: seal_epic
-- ARGV[3]: project
-- ARGV[4]: epic (e.g. parent_branch like "epic/foo")
-- ARGV[5]: hashes_json (JSON object mapping rel_path -> sha256)
-- ARGV[6]: sealed_paths_json (JSON array of sealed paths/patterns)
-- ARGV[7]: strand_id (optional)
-- ARGV[8]: needs_full_gate (optional "0"|"1")
-- ARGV[9]: replace (optional "1"|"true" to replace instead of merge)
--------------------------------------------------------------------------------
elseif action == "seal_epic" then
    local project = string.lower(ARGV[3] or "")
    local epic = ARGV[4] or ""
    if project == "" or epic == "" then
        return redis.error_reply("ERR: Missing project or epic for seal_epic")
    end
    local hashes_raw = non_empty(ARGV[5], "{}")
    local paths_raw = non_empty(ARGV[6], "[]")
    local strand_id = string.lower(ARGV[7] or "")
    local needs_full_gate = ARGV[8] or ""
    local replace = (ARGV[9] == "1" or string.lower(ARGV[9] or "") == "true")

    local ok_h, decoded_h = pcall(cjson.decode, hashes_raw)
    if not ok_h or type(decoded_h) ~= "table" then
        return redis.error_reply("ERR: Invalid hashes_json for seal_epic")
    end
    local ok_p, decoded_p = pcall(cjson.decode, paths_raw)
    if not ok_p or type(decoded_p) ~= "table" then
        return redis.error_reply("ERR: Invalid sealed_paths_json for seal_epic")
    end

    local epic_key = prefix .. "epic:" .. project .. ":" .. epic
    local merged_hashes = {}
    local merged_paths = {}
    local seen_paths = {}

    if not replace and redis.call('EXISTS', epic_key) == 1 then
        local existing_h_raw = redis.call('HGET', epic_key, "sealed_hashes") or "{}"
        local ok_eh, eh = pcall(cjson.decode, existing_h_raw)
        if ok_eh and type(eh) == "table" then
            for k, v in pairs(eh) do
                merged_hashes[tostring(k)] = tostring(v)
            end
        end
        local existing_p_raw = redis.call('HGET', epic_key, "sealed_paths") or "[]"
        local ok_ep, ep = pcall(cjson.decode, existing_p_raw)
        if ok_ep and type(ep) == "table" then
            for _, p in ipairs(ep) do
                local ps = tostring(p)
                if ps ~= "" and not seen_paths[ps] then
                    seen_paths[ps] = true
                    table.insert(merged_paths, ps)
                end
            end
        end
    end

    for k, v in pairs(decoded_h) do
        merged_hashes[tostring(k)] = tostring(v)
    end
    for _, p in ipairs(decoded_p) do
        local ps = tostring(p)
        if ps ~= "" and not seen_paths[ps] then
            seen_paths[ps] = true
            table.insert(merged_paths, ps)
        end
    end

    local existing_nfg = redis.call('HGET', epic_key, "needs_full_gate") or "0"
    local eff_nfg = non_empty(needs_full_gate, existing_nfg)

    local final_hashes_json = encode_json_object(merged_hashes)
    local final_paths_json = encode_json_array(merged_paths)

    redis.call('HSET', epic_key,
        "project", project,
        "epic", epic,
        "sealed_hashes", final_hashes_json,
        "sealed_paths", final_paths_json,
        "sealed_by_strand", strand_id,
        "sealed_at", tostring(now),
        "needs_full_gate", eff_nfg
    )

    if mirror_to_vine then
        copy_hash(epic_key, "vine:epic:" .. project .. ":" .. epic)
    elseif mirror_to_rhizo and redis.call('EXISTS', "rhizo:epic:" .. project .. ":" .. epic) == 1 then
        copy_hash(epic_key, "rhizo:epic:" .. project .. ":" .. epic)
    end

    return string.format(
        '{"status":"OK","project":%s,"epic":%s,"sealed_hashes":%s,"sealed_paths":%s,"needs_full_gate":%s,"sealed_by_strand":%s,"sealed_at":%d}',
        cjson.encode(project),
        cjson.encode(epic),
        final_hashes_json,
        final_paths_json,
        cjson.encode(eff_nfg),
        cjson.encode(strand_id),
        now
    )

--------------------------------------------------------------------------------
-- 14. ACTION: get_epic_seal
-- ARGV[3]: project
-- ARGV[4]: epic
--------------------------------------------------------------------------------
elseif action == "get_epic_seal" then
    local project = string.lower(ARGV[3] or "")
    local epic = ARGV[4] or ""
    if project == "" or epic == "" then
        return redis.error_reply("ERR: Missing project or epic for get_epic_seal")
    end

    local epic_key = prefix .. "epic:" .. project .. ":" .. epic
    if redis.call('EXISTS', epic_key) == 0 and can_cross_mirror then
        local alt_pfx = (prefix ~= "vine:") and "vine:" or "rhizo:"
        local alt_key = alt_pfx .. "epic:" .. project .. ":" .. epic
        if redis.call('EXISTS', alt_key) == 1 then
            copy_hash(alt_key, epic_key)
        end
    end

    if redis.call('EXISTS', epic_key) == 0 then
        return cjson.encode({ status = "NOT_FOUND", project = project, epic = epic })
    end

    local emeta = redis.call('HMGET', epic_key, "sealed_hashes", "sealed_paths", "needs_full_gate", "sealed_by_strand", "sealed_at")
    local h_json = non_empty(emeta[1], "{}")
    local p_json = non_empty(emeta[2], "[]")
    local nfg = non_empty(emeta[3], "0")
    local sbs = emeta[4] or ""
    local sat = tonumber(emeta[5] or 0) or 0

    return string.format(
        '{"status":"OK","project":%s,"epic":%s,"sealed_hashes":%s,"sealed_paths":%s,"needs_full_gate":%s,"sealed_by_strand":%s,"sealed_at":%d}',
        cjson.encode(project),
        cjson.encode(epic),
        h_json,
        p_json,
        cjson.encode(nfg),
        cjson.encode(sbs),
        sat
    )

--------------------------------------------------------------------------------
-- 15. ACTION: mark_epic_pending
-- ARGV[3]: project
-- ARGV[4]: epic
-- ARGV[5]: pending ("1" | "0", default "1")
-- ARGV[6]: reason (optional)
--------------------------------------------------------------------------------
elseif action == "mark_epic_pending" then
    local project = string.lower(ARGV[3] or "")
    local epic = ARGV[4] or ""
    if project == "" or epic == "" then
        return redis.error_reply("ERR: Missing project or epic for mark_epic_pending")
    end
    local pending = non_empty(ARGV[5], "1")
    local reason = ARGV[6] or ""
    local epic_key = prefix .. "epic:" .. project .. ":" .. epic

    if redis.call('EXISTS', epic_key) == 0 and can_cross_mirror then
        local alt_pfx = (prefix ~= "vine:") and "vine:" or "rhizo:"
        local alt_key = alt_pfx .. "epic:" .. project .. ":" .. epic
        if redis.call('EXISTS', alt_key) == 1 then
            copy_hash(alt_key, epic_key)
        end
    end

    if redis.call('EXISTS', epic_key) == 0 then
        redis.call('HSET', epic_key,
            "project", project,
            "epic", epic,
            "sealed_hashes", "{}",
            "sealed_paths", "[]"
        )
    end

    redis.call('HSET', epic_key,
        "needs_full_gate", pending,
        "pending_reason", reason,
        "updated_at", tostring(now)
    )

    if mirror_to_vine then
        copy_hash(epic_key, "vine:epic:" .. project .. ":" .. epic)
    elseif mirror_to_rhizo and redis.call('EXISTS', "rhizo:epic:" .. project .. ":" .. epic) == 1 then
        copy_hash(epic_key, "rhizo:epic:" .. project .. ":" .. epic)
    end

    return cjson.encode({
        status = "OK",
        project = project,
        epic = epic,
        needs_full_gate = pending,
        reason = reason,
        updated_at = now
    })

--------------------------------------------------------------------------------
-- 16. ACTION: sync_base
-- ARGV[3]: strand_id
-- ARGV[4]: base_commit
-- ARGV[5]: intended_merge_base (optional, defaults to base_commit)
-- ARGV[6]: new_state (optional, e.g. "SYNCED")
--------------------------------------------------------------------------------
elseif action == "sync_base" then
    local strand_id = string.lower(ARGV[3] or "")
    if strand_id == "" then
        return redis.error_reply("ERR: Missing strand_id")
    end
    local base_commit = ARGV[4] or ""
    if base_commit == "" then
        return redis.error_reply("ERR: Missing base_commit for sync_base")
    end
    local intended_merge_base = non_empty(ARGV[5], base_commit)
    local new_state = ARGV[6] or ""

    if not ensure_strand_loaded(strand_id) then
        return redis.error_reply("ERR: Strand '" .. strand_id .. "' does not exist")
    end
    local strand_key = prefix .. "strand:" .. strand_id
    local meta = redis.call('HMGET', strand_key, "state", "project")
    local old_state = meta[1] or ""
    local project = meta[2] or ""

    redis.call('HSET', strand_key,
        "base_commit", base_commit,
        "intended_merge_base", intended_merge_base,
        "synced_at", tostring(now)
    )
    local mirror_fields = {
        base_commit = base_commit,
        intended_merge_base = intended_merge_base,
        synced_at = tostring(now)
    }
    local eff_new_state = nil
    if new_state ~= "" and old_state ~= "WOVEN" then
        redis.call('HSET', strand_key,
            "state", new_state,
            "status", new_state,
            "lifecycle_state", new_state
        )
        mirror_fields["state"] = new_state
        mirror_fields["status"] = new_state
        mirror_fields["lifecycle_state"] = new_state
        update_strand_state(strand_id, old_state, new_state, project)
        eff_new_state = new_state
    end
    mirror_strand_fields(strand_id, old_state, eff_new_state, project, mirror_fields, nil)

    publish_monitor("sync_base", strand_id, project, eff_new_state or old_state)

    return cjson.encode({
        status = "OK",
        id = strand_id,
        base_commit = base_commit,
        intended_merge_base = intended_merge_base,
        synced_at = now
    })

else
    return redis.error_reply("ERR: Unknown strand action '" .. action .. "'")
end
