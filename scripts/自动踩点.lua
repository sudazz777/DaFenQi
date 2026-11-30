-- DaFenQi macOS beat detection, clip markers and click-track export.
local function unsigned(bytes, position, count)
    local value = 0
    for index = count - 1, 0, -1 do value = value * 256 + bytes:byte(position + index) end
    return value
end

local function pcm_wave(file)
    local header = file:read(12)
    assert(header and header:sub(1, 4) == 'RIFF' and header:sub(9, 12) == 'WAVE', '无法读取音频。')
    local rate
    while true do
        local chunk = file:read(8)
        if not chunk or #chunk ~= 8 then break end
        local name, length = chunk:sub(1, 4), unsigned(chunk, 5, 4)
        if name == 'fmt ' then
            local format = file:read(math.min(length, 16))
            assert(format and #format == 16 and unsigned(format, 1, 2) == 1
                and unsigned(format, 3, 2) == 1 and unsigned(format, 15, 2) == 16, '音频解码格式不匹配。')
            rate = unsigned(format, 5, 4)
            file:seek('cur', length - 16 + length % 2)
        elseif name == 'data' then
            assert(rate and rate > 100 and length > 0 and length % 2 == 0, '音频没有可读取的采样。')
            return rate, length
        else
            file:seek('cur', length + length % 2)
        end
    end
    error('音频没有可读取的采样。')
end

local function onset_envelope(file, rate, length)
    local hop = math.floor(rate / 100)
    local hopBytes = hop * 2
    local envelope, peak = {}, 0
    local low = 0
    local lowFactor = 1 - math.exp(-2 * math.pi * 180 / rate)
    local previousBass, previousHigh = 0, 0
    local remaining = length
    while remaining > 0 do
        local size = math.min(remaining, hopBytes * 64)
        local block = file:read(size)
        assert(block and #block == size, '音频数据不完整。')
        for offset = 1, size, hopBytes do
            local last = math.min(size, offset + hopBytes - 1)
            local bass, high = 0, 0
            for i = offset, last, 2 do
                local lo, hi = block:byte(i, i + 1)
                local sample = (lo + 256 * (hi < 128 and hi or hi - 256)) / 32768
                low = low + lowFactor * (sample - low)
                bass = bass + low * low
                high = high + (sample - low) ^ 2
            end
            local samples = (last - offset + 1) / 2
            local bassEnergy = math.log(1 + 25 * math.sqrt(bass / samples))
            local highEnergy = math.log(1 + 25 * math.sqrt(high / samples))
            local onset = math.max(0, bassEnergy - previousBass) + 0.65 * math.max(0, highEnergy - previousHigh)
            envelope[#envelope + 1] = onset
            peak = math.max(peak, onset)
            previousBass, previousHigh = bassEnergy, highEnergy
        end
        remaining = remaining - size
    end
    return envelope, hop / rate, peak
end

local function find_beats(file)
    local rate, length = pcm_wave(file)
    local envelope, step, peak = onset_envelope(file, rate, length)
    local duration = length / (2 * rate)
    assert(peak > 0.008 and duration >= 2, '没有检测到足够的节拍。')
    local peaks = {}
    for index = 1, #envelope do
        local value = envelope[index]
        if value >= peak * 0.10 and value > (envelope[index - 1] or -1)
            and value >= (envelope[index + 1] or -1) then
            local recent = peaks[#peaks]
            if not recent or (index - recent) * step > 0.12 then
                peaks[#peaks + 1] = index
            elseif value > envelope[recent] then
                peaks[#peaks] = index
            end
        end
    end
    assert(#peaks >= 3, '没有检测到足够的节拍。')

    local bestScore, period = 0, nil
    for lag = math.floor(0.30 / step), math.ceil(1.0 / step) do
        local score = 0
        for _, index in ipairs(peaks) do
            local near = math.max(envelope[index + lag - 1] or 0, envelope[index + lag] or 0,
                envelope[index + lag + 1] or 0)
            score = score + math.min(near, peak) * math.sqrt(envelope[index])
        end
        score = score * (1 - 0.12 * math.abs(math.log(lag * step / 0.5)))
        if score > bestScore then bestScore, period = score, lag end
    end
    assert(period and bestScore > peak ^ 1.5 * 0.4, '没有找到稳定的节拍间距。')
    local phaseScores = {}
    for _, frame in ipairs(peaks) do
        for offset = -2, 2 do
            local phase = (frame + offset - 1) % period
            phaseScores[phase] = (phaseScores[phase] or 0) + envelope[frame] / (1 + math.abs(offset))
        end
    end
    local phase = 0
    for offset = 1, period - 1 do
        if (phaseScores[offset] or 0) > (phaseScores[phase] or 0) then phase = offset end
    end
    local grid, detected = {}, {}
    local nearest, firstAnchor, lastAnchor = {}, nil, nil
    for _, frame in ipairs(peaks) do
        local beat = math.floor((frame - 1 - phase) / period + 0.5)
        if math.abs(frame - 1 - (phase + beat * period)) <= period * 0.25 then
            if not nearest[beat] or envelope[frame] > envelope[nearest[beat]] then nearest[beat] = frame end
            firstAnchor = firstAnchor and math.min(firstAnchor, beat) or beat
            lastAnchor = lastAnchor and math.max(lastAnchor, beat) or beat
        end
    end
    assert(firstAnchor and lastAnchor > firstAnchor, '没有找到可用的节拍位置。')
    local count, sumX, sumY, sumXX, sumXY = 0, 0, 0, 0, 0
    for beat, frame in pairs(nearest) do
        local y = frame - 1
        count, sumX, sumY = count + 1, sumX + beat, sumY + y
        sumXX, sumXY = sumXX + beat * beat, sumXY + beat * y
    end
    local fitted = (count * sumXY - sumX * sumY) / (count * sumXX - sumX * sumX)
    if fitted >= period * 0.94 and fitted <= period * 1.06 then
        period, phase = fitted, (sumY - fitted * sumX) / count
    end
    for beat = firstAnchor, lastAnchor do
        local position = (phase + beat * period) * step
        if position >= 0 and position < duration then grid[#grid + 1] = position end
        if nearest[beat] then detected[#detected + 1] = (nearest[beat] - 1) * step end
    end
    return {bpm = 60 / (period * step), grid = grid, detected = detected, duration = duration}
end

local function quote(path)
    return "'" .. path:gsub("'", "'\\''") .. "'"
end

local function analyze(path)
    assert(path:sub(1, 1) == '/', '请选择本地音频文件。')
    local command = assert(io.popen('/usr/bin/mktemp -d /tmp/dafenqi-beat.XXXXXX', 'r'), '无法创建临时目录。')
    local folder = command:read('*l')
    command:close()
    assert(folder and folder:match('^/tmp/dafenqi%-beat%.[%w]+$'), '无法创建临时目录。')
    local wav = folder .. '/decoded.wav'
    local file
    local ok, result = pcall(function()
        local status = os.execute('/usr/bin/afconvert -f WAVE -d LEI16@22050 -c 1 --mix '
            .. quote(path) .. ' ' .. quote(wav))
        assert(status == 0 or status == true, 'macOS 无法解码此音频文件。')
        file = assert(io.open(wav, 'rb'), '无法读取解码后的音频。')
        return find_beats(file)
    end)
    if file then file:close() end
    os.remove(wav)
    os.remove(folder)
    if not ok then error(result, 0) end
    return result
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

local function mark_audio_clips(timeline, path, beats, mode, late)
    local rate = tonumber(tostring(timeline:GetSetting('timelineFrameRate')):match('^%d+%.?%d*'))
    assert(rate and rate > 0, '无法获取时间线帧率。')
    local locations, clips = {}, {}
    path = path:gsub('^/Volumes/Macintosh HD/', '/')
    for index, seconds in ipairs(beats) do
        if mode == 0 or index % 2 == mode % 2 then
            local frame = math.floor(seconds * rate + 0.5) + (late and 1 or 0)
            locations[frame] = locations[frame] or index
        end
    end
    for index = 1, timeline:GetTrackCount('audio') do
        for _, item in ipairs(timeline:GetItemListInTrack('audio', index) or {}) do
            if file_path(item:GetMediaPoolItem()) == path then
                clips[#clips + 1] = item
            end
        end
    end
    assert(#clips > 0, '请先把选中的音乐放到当前时间线的音轨。')
    local added, occupied, failed, recolored = 0, 0, 0, 0
    for _, clip in ipairs(clips) do
        -- Clip marker frames use the source position in timeline-rate frames, including trimmed parts.
        local sourceLength = clip:GetLeftOffset() + clip:GetDuration() + clip:GetRightOffset()
        local existing = clip:GetMarkers() or {}
        local pending = {}
        for frame, beatIndex in pairs(locations) do
            if frame >= 0 and frame < sourceLength then
                -- SundayImage uses the original beat index even when a mode skips alternate beats.
                local color = markerColors[beatIndex % #markerColors + 1]
                local name, tag = 'Beat ' .. beatIndex, 'DaFenQiBeat:' .. frame
                local previous = existing[frame]
                local legacyColor = beatIndex % 2 == 1 and 'Blue' or 'Cyan'
                if not previous then
                    clip:AddMarker(frame, color, name, 'DaFenQi 自动踩点', 1, tag)
                    pending[frame] = {color = color}
                elseif previous.customData == tag and previous.name == name and previous.color == legacyColor then
                    if clip:DeleteMarkerAtFrame(frame) then
                        clip:AddMarker(frame, color, name, previous.note, previous.duration, tag)
                        pending[frame] = {color = color, previous = previous}
                    else
                        failed = failed + 1
                    end
                else
                    occupied = occupied + 1
                end
            end
        end
        local actual = clip:GetMarkers() or {}
        for frame, change in pairs(pending) do
            local marker = actual[frame]
            if marker and marker.customData == 'DaFenQiBeat:' .. frame and marker.color == change.color then
                if change.previous then recolored = recolored + 1 else added = added + 1 end
            else
                if not marker and change.previous then
                    local previous = change.previous
                    clip:AddMarker(frame, previous.color, previous.name, previous.note, previous.duration, previous.customData)
                    local restored = (clip:GetMarkers() or {})[frame]
                    assert(restored and restored.customData == previous.customData and restored.color == previous.color,
                        string.format('第 %d 帧的旧节拍标记未能恢复。', frame))
                end
                failed = failed + 1
            end
        end
    end
    return added, occupied, failed, recolored
end

if (...) == 'DaFenQiCore' then
    return {analyze = analyze, mark_audio_clips = mark_audio_clips, write_click_track = write_click_track}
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
local function main()
    local app = rawget(_G, 'resolve') or bmd.scriptapp('Resolve')
    local manager = assert(app:GetProjectManager(), '无法连接 Resolve。')
    local fusion = app:Fusion()
    local ui = fusion.UIManager
    local id = 'DaFenQiAutoBeat'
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
        QLineEdit { background: transparent; border: none; padding: 0; }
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
        QCheckBox { color: #c5d4e9; spacing: 6px; }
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
    local geometry = load_window_position(positionPath, {184, 160, 650, 380})
    local dispatcher = bmd.UIDispatcher(ui)
    local window = dispatcher:AddWindow({ID = id, WindowTitle = '自动踩点', StyleSheet = stylesheet,
        Geometry = geometry, MinimumSize = {490, 320}}, ui:VGroup({Spacing = 10}, {
        ui:Label{Text = '自动踩点', StyleSheet = 'font-size: 22px; font-weight: bold;', Weight = 0},
        ui:Label{Text = '检测音乐节拍，在音乐片段上打标记或导出节拍音频。', StyleSheet = 'color: #afbed5;',
            Weight = 0, WordWrap = true},
        ui:HGroup({Weight = 0, Spacing = 8}, {
            ui:Label{Text = '音乐文件', MinimumSize = {64, 0}, Weight = 0},
            ui:LineEdit{ID = 'File', PlaceholderText = '请选择音乐文件', ReadOnly = true},
            ui:Button{ID = 'Choose', Text = '选择文件', Weight = 0},
        }),
        ui:HGroup({Weight = 0, Spacing = 8}, {
            ui:Label{Text = '输出方式', MinimumSize = {64, 0}, Weight = 0},
            ui:ComboBox{ID = 'Mode'},
        }),
        ui:HGroup({Weight = 0, Spacing = 14}, {
            ui:CheckBox{ID = 'Regular', Text = '保持固定节拍间距', Checked = true, Weight = 0},
            ui:CheckBox{ID = 'Late', Text = '标记延后 1 帧', Checked = true, Weight = 0},
        }),
        ui:Label{ID = 'Status', Text = '选择要分析的音乐文件。', TextFormat = 'PlainText',
            MinimumSize = {0, 46}, WordWrap = true, Weight = 0,
            StyleSheet = 'QLabel {background: #27344a; color: #cad8ef; border: 1px solid #4b607f;'
                .. 'border-radius: 10px; padding: 6px 8px;}'},
        ui:VGap{0, 1},
        ui:HGroup({Weight = 0, Spacing = 8}, {
            ui:Button{ID = 'Close', Text = '关闭', Weight = 0},
            ui:HGap{0, 1},
            ui:Button{ID = 'Create', Text = '给音乐片段打点', StyleSheet = primary, Enabled = false, Weight = 0},
        }),
    }))
    local items = window:GetItems()
    for _, mode in ipairs({'全部节拍', '节拍Ⅰ', '节拍Ⅱ', '导出节拍音频'}) do items.Mode:AddItem(mode) end
    local file, analysis

    local function update_actions()
        local export = items.Mode.CurrentIndex == 3
        items.Late.Enabled = not export
        items.Create.Text = export and '导出 WAV' or '给音乐片段打点'
        items.Create.Enabled = analysis ~= nil
    end

    local function choose()
        local path = fusion:RequestFile('', '', {FReqS_Title = '选择音乐文件'})
        if type(path) ~= 'string' or path == '' then return end
        file, analysis = path, nil
        items.File.Text = path:match('[^/]+$') or path
        items.File.ToolTip = path
        items.Status.Text = '正在检测节拍…'
        items.Choose.Enabled = false
        update_actions()
        local ok, result = pcall(analyze, file)
        if ok then
            analysis = result
            items.Status.Text = string.format('检测到 %d 个节拍 · %.1f BPM', #result.detected, result.bpm)
        else
            items.Status.Text = '检测失败 · ' .. tostring(result)
        end
        items.Choose.Enabled = true
        update_actions()
    end

    local function create()
        if not analysis then return end
        local ok, message = pcall(function()
            local beats = items.Regular.Checked and analysis.grid or analysis.detected
            if items.Mode.CurrentIndex == 3 then
                local path = fusion:RequestFile('', '', {
                    FReqS_Title = '导出节拍音频', FReqB_Saving = true, FReqS_Filter = 'WAV (*.wav)|*.wav',
                })
                if type(path) ~= 'string' or path == '' then return end
                if not path:lower():match('%.wav$') then path = path .. '.wav' end
                write_click_track(path, beats, analysis.duration)
                return '已导出节拍音频 · ' .. path
            end
            local project = manager:GetCurrentProject()
            local timeline = project and project:GetCurrentTimeline()
            assert(timeline, '请打开一条时间线。')
            if app:GetCurrentPage() ~= 'edit' then app:OpenPage('edit') end
            local count, skipped, failed, recolored =
                mark_audio_clips(timeline, file, beats, items.Mode.CurrentIndex, items.Late.Checked)
            if count == 0 and skipped == 0 and failed == 0 and recolored == 0 then
                return '音乐片段没有可添加的节拍。'
            end
            local message = string.format('音乐片段已添加 %d 个标记 · 跳过 %d 个已有标记', count, skipped)
            if recolored > 0 then message = message .. string.format(' · 更新 %d 个旧标记的颜色', recolored) end
            if failed > 0 then message = message .. string.format(' · %d 个未写入', failed) end
            return message
        end)
        if not ok then items.Status.Text = '操作失败 · ' .. tostring(message)
        elseif message then items.Status.Text = message end
    end

    local function close()
        local ok, message = pcall(function()
            save_window_position(prefsDir, positionPath, window.Geometry)
        end)
        if not ok then print('DaFenQi 未能保存窗口位置：' .. tostring(message)) end
        dispatcher:ExitLoop()
    end
    window.On[id].Close = close
    window.On.Close.Clicked = close
    window.On.Choose.Clicked = choose
    window.On.Create.Clicked = create
    window.On.Mode.CurrentIndexChanged = update_actions
    update_actions()
    window:Show()
    dispatcher:RunLoop()
    window:Hide()
end

local ok, message = pcall(main)
if arrowPath then os.remove(arrowPath) end
if not ok then print('DaFenQi 自动踩点：' .. tostring(message)) end
