-- macOS / DaVinci Resolve Studio. Read-only diagnostic, NOT a cleaner.
-- Run from Workspace > Scripts > Utility after opening a test project.
local function main()
    local app = rawget(_G, "resolve")
    if not app and bmd and bmd.scriptapp then app = bmd.scriptapp("Resolve") end
    assert(app, "请在 DaVinci Resolve 中运行此脚本。")
    local manager = assert(app:GetProjectManager(), "无法读取项目管理器。")
    local project = assert(manager:GetCurrentProject(), "请先打开项目。")
    local lines = {}
    local function add(s) lines[#lines + 1] = tostring(s) end
    local function read(object, method)
        local ok, value = pcall(function() return object[method](object) end)
        if ok then return value end
        return nil
    end
    local function scalar(value)
        if value == nil then return "<unavailable>" end
        if type(value) == "table" then return "<table>" end
        return tostring(value):gsub("[\r\n]", " ")
    end
    local function fields(values, predicate)
        if type(values) ~= "table" then add("  <unavailable>"); return end
        local keys = {}
        for key in pairs(values) do
            if predicate(tostring(key):lower()) then keys[#keys + 1] = key end
        end
        table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
        for _, key in ipairs(keys) do add("  " .. tostring(key) .. " = " .. scalar(values[key])) end
    end
    add("Resolve Optimized Media Diagnostic / v0.1 / READ ONLY")
    add("此报告不执行删除、不修改项目、不把媒体 ID 当作磁盘目录 ID。")
    add("Version: " .. scalar(read(app, "GetVersionString")))
    add("Project: " .. scalar(read(project, "GetName")))
    add("Project unique ID: " .. scalar(read(project, "GetUniqueId")))
    add("\nRelevant project settings:")
    local settings = read(project, "GetSetting")
    fields(settings, function(k)
        return k:find("cache", 1, true) or k:find("optimiz", 1, true)
            or k:find("proxy", 1, true)
    end)
    local pool = assert(project:GetMediaPool(), "无法读取媒体池。")
    local root = assert(pool:GetRootFolder(), "无法读取媒体池根目录。")
    local count, truncated = 0, false
    local seen = {}
    local function visit(folder, depth)
        if depth > 100 then add("[folder depth limit]"); return end
        local id = read(folder, "GetUniqueId")
        if id and id ~= "" then
            if seen[id] then return end
            seen[id] = true
        end
        local clips = assert(read(folder, "GetClipList"), "无法完整读取媒体池素材。")
        for _, clip in ipairs(clips) do
            if count >= 2000 then truncated = true; return end
            count = count + 1
            add("\nClip " .. count .. ": " .. scalar(read(clip, "GetName")))
            add("  MediaId = " .. scalar(read(clip, "GetMediaId")))
            add("  UniqueId = " .. scalar(read(clip, "GetUniqueId")))
            fields(read(clip, "GetClipProperty"), function(k)
                return k:find("optimiz", 1, true) or k:find("cache", 1, true)
                    or k:find("proxy", 1, true) or k == "file path" or k == "type"
            end)
        end
        for _, child in ipairs(assert(read(folder, "GetSubFolderList"), "无法完整读取子文件夹。")) do
            visit(child, depth + 1)
            if truncated then return end
        end
    end
    visit(root, 0)
    add("\nClips inspected: " .. count .. (truncated and " (TRUNCATED at 2000)" or ""))

    -- These are candidates only. A directory's name is NOT proof of ownership.
    local cache = type(settings) == "table" and settings.cacheDir or nil
    if type(cache) == "string" and cache:sub(1, 1) == "/" then
        local function quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
        for _, suffix in ipairs({"/OptimizedMedia", "/CacheClip/OptimizedMedia"}) do
            local path = cache:gsub("/+$", "") .. suffix
            add("\nCandidate directory (not verified): " .. path)
            -- -P does not follow symbolic links. No shell expansion of paths.
            local ok, pipe = pcall(io.popen,
                "/usr/bin/find -P " .. quote(path) .. " -maxdepth 3 -print 2>&1", "r")
            if ok and pipe then
                local n = 0
                for entry in pipe:lines() do
                    n = n + 1
                    if n > 1000 then add("[listing truncated at 1000 lines]"); break end
                    add(entry)
                end
                pipe:close()
            else add("<directory listing unavailable>") end
        end
    else
        add("\n缓存路径未由 API 提供；请在项目设置 > 工作文件夹中查看。")
    end
    -- Recheck the project before completing the report.
    local current = manager:GetCurrentProject()
    if not current or read(current, "GetUniqueId") ~= read(project, "GetUniqueId") then
        add("\nWARNING: 项目在诊断期间发生切换；请重新运行。")
    end
    add("\n报告包含本地素材路径及项目名，分享前可脱敏。")
    add("本报告不能证明优化媒体只被本项目使用；共享关系仍须单独核实。")
    local result = table.concat(lines, "\n") .. "\n"
    local home = os.getenv("HOME")
    assert(home, "无法确定用户目录。")
    local base = home .. "/Desktop/Resolve-OptimizedMedia-Diagnostic-" .. os.date("%Y%m%d-%H%M%S")
    local path, file = base .. ".txt", nil
    -- Avoid overwriting another report, including multiple runs in one second.
    for index = 0, 99 do
        path = base .. (index == 0 and "" or "-" .. index) .. ".txt"
        local existing = io.open(path, "rb")
        if existing then existing:close() else file = io.open(path, "wb"); break end
    end
    assert(file, "无法在桌面创建报告；请检查 Resolve 的桌面访问权限。")
    local written, err = file:write(result)
    local closed, closeErr = file:close()
    assert(written and closed, err or closeErr or "报告写入失败。")
    print("诊断完成（未删除任何媒体）。报告位置：\n" .. path)
end

local ok, err = pcall(main)
if not ok then print("优化媒体诊断失败：" .. tostring(err)) end
