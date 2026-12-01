-- Convert DaVinci Resolve music beats to clip markers or export a click track.
local function quote(path)
    return "'" .. path:gsub("'", "'\\''") .. "'"
end

local function little_endian(value, count)
    local bytes = {}
    for index = 1, count do
        bytes[index] = string.char(value % 256)
        value = math.floor(value / 256)
    end
    return table.concat(bytes)
end

local function write_click_track(path, beats, duration)
    local existing = io.open(path, 'rb')
    if existing then existing:close(); error('目标文件已存在，请使用其他文件名。', 0) end
    local rate = 44100
    local samples = math.floor(duration * rate)
    local size = 2 * samples
    assert(size > 0 and size < 4294967260, '音频太长，无法导出 WAV。')
    local file = assert(io.open(path, 'wb'), '无法写入所选位置。')
    local zero = string.rep('\0', 32768)
    local cursor = 0
    local function silence(untilSample)
        local remaining = math.max(0, (untilSample - cursor) * 2)
        while remaining > 0 do
            local bytes = math.min(remaining, #zero)
            assert(file:write(zero:sub(1, bytes)), '写入 WAV 失败。')
            remaining = remaining - bytes
        end
        cursor = math.max(untilSample, cursor)
    end
    local ok, message = pcall(function()
        assert(file:write('RIFF', little_endian(size + 36, 4), 'WAVEfmt ', little_endian(16, 4),
            little_endian(1, 2), little_endian(1, 2), little_endian(rate, 4), little_endian(rate * 2, 4),
            little_endian(2, 2), little_endian(16, 2), 'data', little_endian(size, 4)))
        for index, beat in ipairs(beats) do
            local start = math.floor(beat * rate + 0.5)
            if start < samples and start >= cursor then
                silence(start)
                local length = math.min(math.floor(rate * 0.04), samples - start)
                local click, frequency = {}, index % 2 == 1 and 1200 or 850
                for i = 0, length - 1 do
                    local t = i / rate
                    local value = math.floor(11500 * math.exp(-100 * t) * math.sin(2 * math.pi * frequency * t))
                    click[#click + 1] = little_endian(value % 65536, 2)
                end
                assert(file:write(table.concat(click)), '写入 WAV 失败。')
                cursor = cursor + length
            end
        end
        silence(samples)
    end)
    local closed = file:close()
    if not ok or not closed then
        os.remove(path)
        error(message or '写入 WAV 失败。', 0)
    end
end

local function file_path(media)
    local name = media and media:GetClipProperty('File Path')
    if type(name) == 'table' then name = name['File Path'] end
    return type(name) == 'string' and name:gsub('^/Volumes/Macintosh HD/', '/') or nil
end

local markerColors = {'Blue', 'Cyan', 'Green', 'Yellow', 'Red', 'Pink', 'Purple', 'Fuchsia'}

local function decode_native_beats(hex)
    assert(hex and #hex % 2 == 0 and hex:match('^%x+$'), '无法读取 Resolve 的音乐节拍数据。')
    local blob = hex:gsub('..', function(pair) return string.char(tonumber(pair, 16)) end)
    local size = 0
    for i = 5, 8 do size = size * 256 + (blob:byte(i) or 0) end
    assert(blob:sub(1, 4) == '\0\0\0\2' and size == #blob - 8, '无法识别 Resolve 的节拍数据格式。')
    local ffi = require('ffi')
    local data = blob:sub(10)
    if blob:byte(9) == 129 then
        ffi.cdef[[
            unsigned long long ZSTD_getFrameContentSize(const void *src, size_t srcSize);
            size_t ZSTD_decompress(void *dst, size_t dstCapacity, const void *src, size_t compressedSize);
            unsigned ZSTD_isError(size_t code);
        ]]
        local ok, zstd = pcall(ffi.load, '/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Libraries/libzstd.1.dylib')
        if not ok then ok, zstd = pcall(ffi.load, 'zstd.1') end
        assert(ok, '找不到 Resolve 自带的节拍解码库。')
        local length = tonumber(zstd.ZSTD_getFrameContentSize(data, #data))
        assert(length > 0 and length <= 4194304, 'Resolve 节拍数据大小异常。')
        local decoded = ffi.new('uint8_t[?]', length)
        local written = zstd.ZSTD_decompress(decoded, length, data, #data)
        assert(zstd.ZSTD_isError(written) == 0 and tonumber(written) == length, '无法解开 Resolve 节拍数据。')
        data = ffi.string(decoded, length)
    else
        assert(blob:byte(9) == 128, '无法识别 Resolve 的节拍压缩格式。')
    end

    local pos, beats, shown = 1, {}, false
    local function varint()
        local number, scale = 0, 1
        for _ = 1, 10 do
            local byte = assert(data:byte(pos), 'Resolve 节拍数据不完整。')
            pos = pos + 1
            number = number + (byte % 128) * scale
            if byte < 128 then return number end
            scale = scale * 128
        end
        error('Resolve 节拍数据格式异常。', 0)
    end
    local value = ffi.new('float[1]')
    while pos <= #data do
        local key = varint()
        local field, wire = math.floor(key / 8), key % 8
        if wire == 0 then
            local flag = varint()
            if field == 21 then shown = flag == 1 end
        elseif wire == 2 then
            local length = varint()
            pos = pos + length
        elseif wire == 1 then
            pos = pos + 8
        elseif wire == 5 then
            assert(pos + 3 <= #data, 'Resolve 节拍数据不完整。')
            if field == 16 then
                ffi.copy(value, data:sub(pos, pos + 3), 4)
                local seconds = tonumber(value[0])
                assert(seconds >= 0 and seconds < math.huge and
                    (not beats[#beats] or seconds > beats[#beats]), 'Resolve 拍点顺序异常。')
                beats[#beats + 1] = seconds
            end
            pos = pos + 4
        else
            error('无法识别 Resolve 的节拍字段。', 0)
        end
        assert(pos <= #data + 1, 'Resolve 节拍数据不完整。')
    end
    return beats, shown
end

local function xml_value(xml, tag)
    return xml:match('<' .. tag .. '>([^<]*)</' .. tag .. '>')
end

local function beats_in_archive(xml, track, path, start, duration, sourceStart)
    local tracks = assert(xml:match('<AudioTrackVec[^>]*>(.-)</AudioTrackVec>'), '归档里没有音频轨。')
    local escapedPath = path:gsub('&', '&amp;'):gsub('<', '&lt;'):gsub('>', '&gt;')
    local matched, index = nil, 0
    for audio in tracks:gmatch('<Sm2TiTrack%s[^>]*>(.-)</Sm2TiTrack>') do
        index = index + 1
        if index == track then
            for clip in audio:gmatch('<Sm2TiAudioClip%s[^>]*>(.-)</Sm2TiAudioClip>') do
                local length = xml_value(clip, 'Duration')
                local position = xml_value(clip, 'Start')
                local archivedPath = xml_value(clip, 'MediaFilePath')
                if position and tonumber(position:match('^-?%d+')) == start and
                    length and tonumber(length:match('^%d+')) == duration and
                    (tonumber(xml_value(clip, 'In')) or 0) == sourceStart and
                    archivedPath and archivedPath:gsub('^/Volumes/Macintosh HD/', '/') == escapedPath then
                    assert(not matched, '归档里存在多个相同片段，请单独选择一个音乐片段。')
                    matched = clip
                end
            end
            break
        end
    end
    assert(matched, '无法核对所选音乐片段的起止帧。')
    local timemap = xml_value(matched, 'MediaTimemapBA')
    assert(timemap and #timemap == 18 and timemap:sub(1, 2) == '02',
        '暂时无法核对该音乐片段的拍点位置，请使用原速源音频。')
    return decode_native_beats(xml_value(matched, 'FieldsBlob'))
end

local function selected_audio_clip(timeline)
    local target, track
    for _, clip in ipairs(timeline:GetSelectedClips() or {}) do
        local location = clip:GetTrackTypeAndIndex()
        if type(location) == 'table' and location[1] == 'audio' then
            assert(not target, '请只选择一个音乐片段。')
            target, track = clip, tonumber(location[2])
        end
    end
    return target, track
end

local function selected_native_target(app, timeline)
    assert(app:GetCurrentPage() == 'edit', '请在剪辑页选中音乐片段。')
    local version = app:GetVersionString()
    assert(app:IsStudio() and type(version) == 'string' and version:match('^21%.2%.'),
        '内置拍点转换目前支持 Resolve Studio 21.2。')
    local target, track = selected_audio_clip(timeline)
    assert(target and track, '请先在剪辑页选中一个音乐片段。')
    local path = file_path(target:GetMediaPoolItem())
    assert(path, '无法找到所选音乐的源文件。')
    local start, duration, left = target:GetStart(), target:GetDuration(), target:GetLeftOffset()
    local sourceStart, sourceEnd = target:GetSourceStartFrame(), target:GetSourceEndFrame()
    local fps = tonumber(tostring(timeline:GetSetting('timelineFrameRate')):match('^%d+%.?%d*'))
    assert(fps and fps > 0, '无法获取时间线帧率。')
    assert(type(sourceStart) == 'number' and type(sourceEnd) == 'number' and left == sourceStart,
        '暂时无法核对该片段的源帧范围，请使用原速音乐片段。')
    local span = sourceEnd - sourceStart
    if span == duration - 1 then
        -- Some untrimmed audio clips report the last included frame.
        local startTime, endTime = target:GetSourceStartTime(), target:GetSourceEndTime()
        if type(startTime) == 'number' and type(endTime) == 'number' and
            math.abs((endTime - startTime) * fps - duration) < 0.25 then span = duration end
    end
    assert(span == duration, '暂时无法核对该片段的源帧范围，请使用原速音乐片段。')
    return {timelineID = assert(timeline:GetUniqueId()), clipID = assert(target:GetUniqueId()),
        track = track, path = path, start = start, duration = duration, left = left,
        sourceStart = sourceStart, sourceEnd = sourceEnd, fps = fps}
end

local function check_native_target(timeline, target)
    assert(timeline and timeline:GetUniqueId() == target.timelineID,
        '已切换时间线。请在当前时间线重新转换。')
    local clip, track = selected_audio_clip(timeline)
    assert(clip and clip:GetUniqueId() == target.clipID and track == target.track,
        '已更改选中的音乐片段，请重新转换。')
    assert(clip:GetStart() == target.start and clip:GetDuration() == target.duration and
        clip:GetLeftOffset() == target.left and clip:GetSourceStartFrame() == target.sourceStart and
        clip:GetSourceEndFrame() == target.sourceEnd and
        file_path(clip:GetMediaPoolItem()) == target.path,
        '音乐片段的素材或位置已改变，请重新转换。')
    return clip
end

local function read_native_beats(app, timeline, target)
    local tmp = os.tmpname()
    local file = tmp .. '.drt'
    local ok, beats, shown = pcall(function()
        assert(timeline:Export(file, app.EXPORT_DRT, app.EXPORT_NONE), '无法读取 Resolve 时间线归档。')
        local pipe = assert(io.popen('/usr/bin/unzip -p ' .. quote(file) .. " 'SeqContainer/*.xml'", 'r'))
        local xml = pipe:read('*a')
        pipe:close()
        assert(xml and xml ~= '', '无法读取 Resolve 时间线内容。')
        return beats_in_archive(xml, target.track, target.path, target.start, target.duration, target.sourceStart)
    end)
    os.remove(tmp)
    os.remove(file)
    if not ok then error(beats, 0) end
    return beats, shown
end

local function apply_native_markers(clip, beats, fps, left, duration, mode)
    local desired = {}
    for index, seconds in ipairs(beats) do
        if mode == 0 or index % 2 == mode % 2 then
            local frame = math.floor(seconds * fps + 0.5)
            if frame >= left and frame < left + duration and not desired[frame] then
                desired[frame] = {name = 'Beat ' .. index, color = markerColors[index % #markerColors + 1]}
            end
        end
    end
    assert(next(desired), '片段当前显示的范围里没有符合条件的拍点。')
    local function tag(frame) return 'DaFenQiBeat:' .. frame end
    local nativeNote = 'DaFenQi 达芬奇节拍'
    local original = clip:GetMarkers() or {}
    local removed, added = {}, {}
    local preserved, kept = 0, 0
    local ok, reason = pcall(function()
        for frame, old in pairs(original) do
            local ours = old.customData == tag(frame) and old.name and old.name:match('^Beat %d+$') and
                (old.note == nativeNote or old.note == 'DaFenQi 自动踩点') and old.duration == 1
            if ours and frame >= left and frame < left + duration then
                local marker = desired[frame]
                if marker and marker.name == old.name and marker.color == old.color and old.note == nativeNote then
                    desired[frame] = nil
                    kept = kept + 1
                else
                    assert(clip:DeleteMarkerAtFrame(frame), '无法替换旧节拍标记。')
                    removed[frame] = old
                end
            end
        end
        for frame, marker in pairs(desired) do
            if original[frame] and not removed[frame] then
                preserved = preserved + 1
            else
                added[frame] = marker
                assert(clip:AddMarker(frame, marker.color, marker.name, nativeNote, 1, tag(frame)), '无法添加节拍标记。')
            end
        end
        local actual = clip:GetMarkers() or {}
        for frame, marker in pairs(added) do
            local item = actual[frame]
            assert(item and item.customData == tag(frame) and item.name == marker.name and
                item.color == marker.color and item.note == nativeNote, '写入的节拍标记未通过核对。')
        end
        for frame in pairs(removed) do
            assert(added[frame] or not actual[frame], '旧节拍标记未成功清除。')
        end
    end)
    if not ok then
        local actual = clip:GetMarkers() or {}
        for frame, marker in pairs(added) do
            local item = actual[frame]
            if item and item.customData == tag(frame) and item.name == marker.name and item.note == nativeNote then
                clip:DeleteMarkerAtFrame(frame)
            end
        end
        actual = clip:GetMarkers() or {}
        for frame, old in pairs(removed) do
            if not actual[frame] then
                clip:AddMarker(frame, old.color, old.name, old.note, old.duration, old.customData)
            end
        end
        actual = clip:GetMarkers() or {}
        for frame, old in pairs(removed) do
            local item = actual[frame]
            assert(item and item.color == old.color and item.name == old.name and
                item.duration == old.duration and item.note == old.note and
                item.customData == old.customData, '写入失败，部分旧标记未能恢复。')
        end
        error(reason, 0)
    end
    local count, replaced = kept, 0
    for _ in pairs(added) do count = count + 1 end
    for _ in pairs(removed) do replaced = replaced + 1 end
    return count, replaced, preserved
end

if (...) == 'DaFenQiCore' then
    return {write_click_track = write_click_track, beats_in_archive = beats_in_archive,
        apply_native_markers = apply_native_markers}
end

local function load_window_position(path, geometry)
    local file = path and io.open(path, 'r')
    if not file then return geometry end
    local saved = file:read(64) or ''
    file:close()
    local x, y = saved:match('^%s*([+-]?%d+)%s+([+-]?%d+)%s*$')
    x, y = tonumber(x), tonumber(y)
    if x and y and math.abs(x) <= 65536 and math.abs(y) <= 65536 then
        geometry[1], geometry[2] = x, y
    end
    return geometry
end

local function save_window_position(directory, path, geometry)
    if not path then return end
    local x, y = tonumber(geometry and geometry[1]), tonumber(geometry and geometry[2])
    if not (x and y and math.abs(x) <= 65536 and math.abs(y) <= 65536) then return end
    os.execute('/bin/mkdir -p ' .. quote(directory))
    local temp = path .. '.tmp'
    local file = assert(io.open(temp, 'w'))
    local written, writeError = file:write(string.format('%d %d\n', math.floor(x), math.floor(y)))
    local closed, closeError = file:close()
    local renamed, renameError
    if written and closed then renamed, renameError = os.rename(temp, path) end
    if not renamed then
        os.remove(temp)
        error(writeError or closeError or renameError)
    end
end

local arrowPath
local scriptPath = debug.getinfo(1, 'S').source:match('^@(.+)/[^/]+$')
local menuError = {
    helper = '请重新安装自动踩点，补齐界面辅助程序。',
    accessibility = '请在 macOS「隐私与安全性 → 辅助功能」允许界面操作，然后重试。',
    ['screen-permission'] = '请在 macOS「隐私与安全性 → 屏幕与系统音频录制」允许读取达芬奇窗口，然后重试。',
    focus = '操作时达芬奇已离开前台，请在达芬奇窗口内重试。',
    occluded = '界面遮住了音乐片段，请移动插件窗口，让选中的音乐露出来。',
    window = '没有识别到当前剪辑时间线。请显示时间线标签栏后重试。',
    capture = '未能读取达芬奇窗口。请检查屏幕录制权限后重试。',
    clip = '未能定位选中的音乐片段。请让片段显示在时间线上，必要时放大后重试。',
    ['menu-open'] = '达芬奇已有菜单打开，请关闭菜单后重试。',
    menu = '未找到该片段的「显示音乐节拍」命令。',
    ['menu-changed'] = '操作时达芬奇菜单已关闭或改变。',
    ['menu-state'] = '无法核对「显示音乐节拍」的勾选状态。',
    ['menu-action'] = '达芬奇没有执行拍点显示命令。',
    ['menu-timeout'] = '定位片段或操作菜单超时，请保持达芬奇在前台重试。',
}

local function run_menu_helper(action, ...)
    local path = scriptPath and scriptPath .. '/.dafenqi-beat-ui'
    local file = path and io.open(path, 'rb')
    if not file then return 'helper' end
    file:close()
    local args = {quote(path), quote(action)}
    for _, value in ipairs({...}) do args[#args + 1] = quote(value) end
    local pipe = io.popen(table.concat(args, ' ') .. ' 2>/dev/null', 'r')
    if not pipe then return 'helper' end
    local result = pipe:read('*l')
    pipe:close()
    return result or 'helper'
end

local function main()
    local app = rawget(_G, 'resolve') or bmd.scriptapp('Resolve')
    local manager = assert(app:GetProjectManager(), '无法连接 Resolve。')
    local fusion = app:Fusion()
    local ui = fusion.UIManager
    local id = 'DaFenQiAutoBeatNative'
    for _, existing in pairs(ui:FindWindows(id) or {}) do
        if existing.Visible then existing:Raise(); return end
    end
    -- Same chevron pixels as the SRT panels, embedded for standalone installation.
    local arrow = table.concat({
        '89504e470d0a1a0a0000000d494844520000000e0000000a080600000084d96fc7',
        '000000514944415478da63b8f4f03b033998811a1a770171351ec5d55035281ab9',
        '80f83910ffc7a1b91a2af71caa16c546231c9a913519e1f223ba66ac9a70050eb',
        '266ac9af0852a4c33564d84a243128aa91b8f00e18e8d2847c8d00f0000000049',
        '454e44ae426082',
    })
    arrowPath = assert(os.tmpname(), '无法创建面板图标文件。')
    local icon = assert(io.open(arrowPath, 'wb'), '无法打开面板图标文件。')
    local written = icon:write((arrow:gsub('..', function(byte) return string.char(tonumber(byte, 16)) end)))
    local closed = icon:close()
    assert(written and closed, '无法写入面板图标。')
    local iconUrl = arrowPath:gsub('\\', '\\\\'):gsub('"', '\\"')
    local stylesheet = ([[
        QWidget { background-color: #191f2c; color: #edf3ff; font-size: 13px; }
        QDialog, QMainWindow { background: qlineargradient(x1:0, y1:0, x2:1, y2:1,
            stop:0 #2b3c57, stop:0.55 #222a3a, stop:1 #171c28); }
        QLabel { background: transparent; border: none; }
        QPushButton, QComboBox { background: qlineargradient(x1:0, y1:0, x2:0, y2:1,
            stop:0 #394860, stop:1 #2a3549); color: #edf3ff; border: 1px solid #4b5d79;
            border-radius: 10px; padding: 6px 12px; min-height: 18px; }
        QPushButton:hover, QComboBox:hover { border-color: #88a4d2; }
        QPushButton:disabled { color: #8290a7; background: #263042; border-color: #3d4b62; }
        QComboBox { padding-right: 34px; }
        QComboBox::drop-down { subcontrol-origin: border; subcontrol-position: top right;
            width: 28px; margin: 2px 2px 2px 0; border: none; background-color: rgba(38, 51, 74, 64);
            border-top-right-radius: 8px; border-bottom-right-radius: 8px; }
        QComboBox::down-arrow { image: url("@ARROW@"); width: 14px; height: 10px; }
        QComboBox QAbstractItemView { background: #29364d; color: #edf3ff; outline: 0;
            border: 1px solid #4b5d79; selection-background-color: #395b94; selection-color: #ffffff; }
        QComboBox QAbstractItemView::item { min-height: 24px; padding: 3px 7px; }
        QComboBox QAbstractItemView::item:hover { background: #344664; }
        QComboBox QAbstractItemView::item:selected { background: #395b94; color: #ffffff; }
    ]]):gsub('@ARROW@', function() return iconUrl end)
    local primary = [[
        QPushButton { background: qlineargradient(x1:0, y1:0, x2:0, y2:1, stop:0 #5188e9, stop:1 #325fc1);
            border-color: #6a9af1; border-radius: 12px; color: #ffffff; font-weight: bold; }
        QPushButton:hover { background: #5687e0; }
        QPushButton:pressed { background: #2b55a7; }
        QPushButton:disabled { background: #303e57; border-color: #4b5c77; color: #8290a7; }
    ]]
    local home = os.getenv('HOME')
    local prefsDir = home and home .. '/Library/Application Support/DaFenQi'
    local positionPath = prefsDir and prefsDir .. '/window-position-auto-beat.txt'
    local geometry = load_window_position(positionPath, {184, 160, 650, 290})
    local dispatcher = bmd.UIDispatcher(ui)
    local window = dispatcher:AddWindow({ID = id, WindowTitle = '自动踩点', StyleSheet = stylesheet,
        Geometry = geometry, MinimumSize = {490, 285}}, ui:VGroup({Spacing = 10}, {
        ui:Label{Text = '自动踩点', StyleSheet = 'font-size: 22px; font-weight: bold;', Weight = 0},
        ui:Label{Text = '沿用达芬奇检测的拍点，在所选音乐片段上写入标记。', StyleSheet = 'color: #afbed5;',
            Weight = 0, WordWrap = true},
        ui:HGroup({Weight = 0, Spacing = 8}, {
            ui:Label{Text = '输出方式', MinimumSize = {64, 0}, Weight = 0},
            ui:ComboBox{ID = 'Mode'},
        }),
        ui:Label{ID = 'Status', TextFormat = 'PlainText',
            MinimumSize = {0, 46}, WordWrap = true, Weight = 0,
            StyleSheet = 'QLabel {background: #27344a; color: #cad8ef; border: 1px solid #4b607f;'
                .. 'border-radius: 10px; padding: 6px 8px;}'},
        ui:VGap{0, 1},
        ui:HGroup({Weight = 0, Spacing = 8}, {
            ui:Button{ID = 'Close', Text = '关闭', Weight = 0},
            ui:HGap{0, 1},
            ui:Button{ID = 'Create', Text = '转为片段标记', StyleSheet = primary, Weight = 0},
        }),
    }))
    window:SetAttribute('WA_QuitOnClose', false)
    local timer = ui:Timer{ID = id .. arrowPath:match('[^/]+$'):gsub('[^%w]', ''),
        Interval = 2500, SingleShot = true}
    local items = window:GetItems()
    for _, mode in ipairs({'全部节拍', '节拍Ⅰ', '节拍Ⅱ', '导出节拍音频'}) do items.Mode:AddItem(mode) end
    local nativeJob

    local function error_text(message)
        return (tostring(message):gsub('^[^\n]-%.lua:%d+:%s*', ''))
    end

    local function update_actions()
        items.Mode.Enabled = not nativeJob
        items.Create.Text = nativeJob and '取消等待' or
            (items.Mode.CurrentIndex == 3 and '导出 WAV' or '转为片段标记')
    end

    local function show_hint()
        items.Status.Text = '在剪辑页选中音乐片段，再点击转换。'
    end

    local function export_wav(beats, duration)
        local path = fusion:RequestFile('', '', {
            FReqS_Title = '导出节拍音频', FReqB_Saving = true, FReqS_Filter = 'WAV (*.wav)|*.wav',
        })
        if type(path) ~= 'string' or path == '' then return end
        if not path:lower():match('%.wav$') then path = path .. '.wav' end
        write_click_track(path, beats, duration)
        return '已导出节拍音频 · ' .. path
    end

    local function current_timeline()
        local project = manager:GetCurrentProject()
        return project and project:GetCurrentTimeline()
    end

    local function change_beat_display(job, action)
        local function verify()
            assert(app:GetCurrentPage() == 'edit', '已离开剪辑页，请重新转换。')
            local project = manager:GetCurrentProject()
            local timeline = project and project:GetCurrentTimeline()
            local clip = check_native_target(timeline, job.target)
            local selection = timeline:GetSelectedClips() or {}
            assert(#selection == 1, '要自动操作原生拍点，请只选中这一段音乐。')
            return project:GetName(), timeline:GetName(), clip:GetName()
        end
        local projectName, timelineName, clipName = verify()
        local panelHidden = false
        local ok, message = pcall(function()
            local result = run_menu_helper('open', projectName, timelineName, clipName)
            if result == 'occluded' or result == 'clip' then
                window:Hide()
                panelHidden = true
                result = run_menu_helper('open', projectName, timelineName, clipName)
            end
            local id, x, y, oldX, oldY = result:match(
                '^menu (%d+) ([%d%.%-]+) ([%d%.%-]+) ([%d%.%-]+) ([%d%.%-]+)$')
            assert(id and tonumber(x) and tonumber(y) and tonumber(oldX) and tonumber(oldY),
                menuError[result] or '无法打开所选音乐片段的拍点菜单。')
            local same, reason = pcall(verify)
            if not same then
                run_menu_helper('dismiss', id, x, y, oldX, oldY)
                error(reason, 0)
            end
            result = run_menu_helper(action, id, x, y, oldX, oldY)
            assert(result == 'ok', menuError[result] or '执行拍点菜单命令失败。')
        end)
        if panelHidden then window:Show() end
        if not ok then error(message, 0) end
    end

    local function finish_native(message)
        timer:Stop()
        nativeJob = nil
        update_actions()
        if message then items.Status.Text = message else show_hint() end
    end

    local function write_native(job, clip, beats)
        local fps, left, duration = job.target.fps, job.target.left, job.target.duration
        if job.mode == 3 then
            local audible = {}
            for _, beat in ipairs(beats) do
                local relative = beat - left / fps
                if relative >= 0 and relative < duration / fps then audible[#audible + 1] = relative end
            end
            assert(#audible > 0, '片段当前显示的范围里没有拍点。')
            return export_wav(audible, duration / fps)
        end
        local count, replaced, preserved = apply_native_markers(clip, beats, fps, left, duration, job.mode)
        local status = string.format('已保留或写入 %d 个达芬奇节拍标记 · 替换了 %d 个旧标记', count, replaced)
        if preserved > 0 then status = status .. string.format(' · 保留 %d 个原有标记', preserved) end
        return status
    end

    local function check_for_beats()
        local job = nativeJob
        if not job then return end
        if os.time() >= job.deadline then
            finish_native('读取拍点超时。分析完成后可再次点击转换。')
            return
        end
        local ok, ready, message = pcall(function()
            assert(app:GetCurrentPage() == 'edit', '已离开剪辑页，请回到剪辑页重新转换。')
            local timeline = current_timeline()
            check_native_target(timeline, job.target)
            local beats, shown = read_native_beats(app, timeline, job.target)
            if #beats == 0 then
                if not shown and not job.requested then
                    change_beat_display(job, 'show')
                    job.requested = true
                end
                return false
            end
            local clip = check_native_target(current_timeline(), job.target)
            local message = write_native(job, clip, beats)
            if message and shown and (job.mode ~= 3 or job.requested) then
                items.Status.Text = '拍点已处理，正在关闭达芬奇白线…'
                items.Status:Repaint()
                local hidden, reason = pcall(function()
                    change_beat_display(job, 'hide')
                    local current = current_timeline()
                    check_native_target(current, job.target)
                    local _, stillShown = read_native_beats(app, current, job.target)
                    assert(not stillShown, '达芬奇仍在显示白线。')
                end)
                if hidden then
                    message = message .. ' · 已隐藏原生白线'
                else
                    message = message .. '。未自动隐藏白线。' .. error_text(reason)
                end
            end
            return true, message
        end)
        if not ok then
            finish_native('操作失败 · ' .. error_text(ready))
        elseif ready then
            finish_native(message)
        else
            items.Status.Text = '达芬奇正在分析音乐。拍点生成后会自动继续。'
            timer:Start()
        end
    end

    local function create()
        if nativeJob then finish_native('已取消等待。'); return end
        local ok, target = pcall(function()
            return selected_native_target(app, assert(current_timeline(), '请打开一条时间线。'))
        end)
        if not ok then items.Status.Text = '操作失败 · ' .. error_text(target); return end
        nativeJob = {target = target, mode = items.Mode.CurrentIndex, deadline = os.time() + 90}
        update_actions()
        items.Status.Text = '正在读取达芬奇节拍…'
        items.Status:Repaint()
        check_for_beats()
    end

    local function close()
        timer:Stop()
        nativeJob = nil
        local ok, message = pcall(function()
            save_window_position(prefsDir, positionPath, window.Geometry)
        end)
        if not ok then print('DaFenQi 未能保存窗口位置：' .. tostring(message)) end
        dispatcher:ExitLoop()
    end
    window.On[id].Close = close
    window.On.Close.Clicked = close
    window.On.Create.Clicked = create
    window.On.Mode.CurrentIndexChanged = update_actions
    dispatcher.On.Timeout = function(event)
        if event.who == timer.ID then check_for_beats() end
    end
    show_hint()
    window:Show()
    local ok, message = pcall(function() dispatcher:RunLoop() end)
    timer:Stop()
    dispatcher.On.Timeout = nil
    window:Hide()
    if not ok then error(message, 0) end
end

local ok, message = pcall(main)
if arrowPath then os.remove(arrowPath) end
if not ok then print('DaFenQi 自动踩点：' .. tostring(message)) end
