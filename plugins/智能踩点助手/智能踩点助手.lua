-- DaFenQi Plugin Version: 1.1.3
local title = '智能踩点助手'
local app = rawget(_G, 'resolve') or bmd.scriptapp('Resolve')
local manager = assert(app:GetProjectManager(), '无法连接达芬奇。')
local fusion = app:Fusion()
local ui = assert(fusion.UIManager, '需要 DaVinci Resolve Studio 的脚本界面。')
local windowID = 'DaFenQiBeatAssistant'
for _, existing in ipairs(ui:FindWindows(windowID) or {}) do
    if existing.Visible then existing:Raise(); return end
end

local directory = assert(os.getenv('HOME')) .. '/Library/Application Support/DaFenQi/BeatAssistant/'
local tools = dofile(directory .. 'beat_tools.lua')
local engine = directory .. 'ibt'
local dispatcher = bmd.UIDispatcher(ui)
local theme = [[
    QWidget {background:#1b1e24;color:#e6e9ef;font-size:13px;}
    QLabel {background:transparent;}
    QPushButton {background:#303746;border:1px solid #475064;border-radius:5px;
        padding:6px 8px;min-height:20px;}
    QPushButton:hover {border-color:#78a4c9;}
    QPushButton:checked {background:#644e91;border-color:#a590ce;color:white;font-weight:600;}
    QPushButton:disabled {color:#747e8e;background:#262b35;border-color:#353c4a;}
    QCheckBox {spacing:8px;}
]]
local primary = [[QPushButton {background:#644e91;border:1px solid #9077bf;
    border-radius:5px;color:white;font-weight:600;}
    QPushButton:hover {background:#745ca3;}
    QPushButton:disabled {background:#262b35;color:#747e8e;border-color:#353c4a;}]]

local function details()
    local project = manager:GetCurrentProject()
    local timeline = project and project:GetCurrentTimeline()
    return project, timeline
end

local function context_line()
    local project, timeline = details()
    return '工程  ' .. (project and project:GetName() or '—') .. '     ·     时间线  '
        .. (timeline and timeline:GetName() or '—')
end

-- Reserve the footer before the first show so macOS does not resize the window while painting it.
local windowHeight = 380
local window = dispatcher:AddWindow({
    ID = windowID, WindowTitle = title, Geometry = {160, 160, 570, windowHeight},
    MinimumSize = {540, windowHeight}, StyleSheet = theme,
    WindowFlags = {Tool = true, WindowTitleHint = true, WindowCloseButtonHint = true},
    Events = {Close = true},
}, ui:VGroup{Spacing = 10,
    ui:Label{Text = title, StyleSheet = 'font-size:23px;font-weight:700;', Weight = 0},
    ui:Label{ID = 'Context', Text = context_line(), TextFormat = 'PlainText',
        StyleSheet = 'color:#abb4c5;', WordWrap = true, Weight = 0},
    ui:Label{ID = 'Source', Text = '请在时间线选中一段音乐。', TextFormat = 'PlainText',
        StyleSheet = 'color:#abb4c5;', WordWrap = true, Weight = 0},
    ui:HGroup{Spacing = 8, Weight = 0,
        ui:Button{ID = 'DetectTimeline', Text = '识别时间线', StyleSheet = primary, Weight = 1},
        ui:Button{ID = 'Choose', Text = '选择音乐文件', Weight = 0},
    },
    ui:HGroup{Spacing = 6, Weight = 0,
        ui:Button{ID = 'AllBeats', Text = '全部拍点', Checkable = true, Weight = 1},
        ui:Button{ID = 'OddBeats', Text = '拍子Ⅰ', Checkable = true, Weight = 1},
        ui:Button{ID = 'EvenBeats', Text = '拍子Ⅱ', Checkable = true, Weight = 1},
        ui:Button{ID = 'ClickAudio', Text = '拍子音频', Checkable = true, Weight = 1},
    },
    ui:CheckBox{ID = 'Regular', Text = '假定拍子无变化', Checked = true, Weight = 0},
    ui:Label{ID = 'Stats', Text = 'BPM —     ·     拍点 —',
        StyleSheet = 'color:#a5d4ef;font-size:14px;font-weight:600;', Weight = 0},
    ui:VGap{0, 1},
    ui:Button{ID = 'Create', Text = '创建标记', StyleSheet = primary, Enabled = false, Weight = 0},
    ui:Label{ID = 'Status', Text = '选中时间线上的音乐后，点击「识别时间线」。', TextFormat = 'PlainText',
        StyleSheet = 'background:#242c39;border:1px solid #3b4659;border-radius:6px;padding:8px;',
        MinimumSize = {0, 40}, WordWrap = true, Weight = 0},
})
window:SetAttribute('WA_QuitOnClose', false)
local items = window:GetItems()
local modeButtons = {'AllBeats', 'OddBeats', 'EvenBeats', 'ClickAudio'}
local selectedMode = 1
local source, beats, regular, bpm, target
local busy = false

local function clip_range(clip, fps)
    local speed = clip:GetSpeed() or {}
    local left = tonumber(clip:GetLeftOffset(true))
    local duration = tonumber(clip:GetDuration(true))
    local first = tonumber(clip:GetSourceStartTime())
    local last = tonumber(clip:GetSourceEndTime())
    local percentage = tonumber(speed.Percentage)
    assert(percentage and math.abs(percentage - 100) < 0.0001 and not speed.Reverse
        and not speed.ReverseSpeed and left and duration and duration > 0 and first and last
        and math.abs(first * fps - left) <= 0.51
        and math.abs((last - first) * fps - duration) <= 0.51,
        '音乐片段存在变速或帧映射异常。请选择原速正向播放的音乐。')
    return left, duration, first, last
end

local function audible_beats(list, relative)
    if not target then return list end
    local audible = {}
    for _, beat in ipairs(list) do
        if beat >= target.first and beat < target.last then
            audible[#audible + 1] = relative and beat - target.first or beat
        end
    end
    return audible
end

local function update()
    items.Choose.Enabled = not busy
    items.DetectTimeline.Enabled = not busy
    items.Create.Enabled = not busy and beats ~= nil
    for index, id in ipairs(modeButtons) do
        items[id].Enabled = not busy
        items[id].Checked = selectedMode == index - 1
    end
    items.Regular.Enabled = not busy
    items.Create.Text = selectedMode == 3 and '导出拍子音频' or '创建标记'
    local list = items.Regular.Checked and regular or beats
    items.Stats.Text = bpm and string.format('BPM %.1f     ·     拍点 %d', bpm, #audible_beats(list))
        or 'BPM —     ·     拍点 —'
end

local function write_markers(list, mode)
    local project, timeline = details()
    assert(timeline, '请先打开含有这段音乐的时间线。')
    if target then
        assert(project:GetUniqueId() == target.project and timeline:GetUniqueId() == target.timeline,
            '当前工程或时间线已切换，请重新识别音乐。')
    end
    local fps = tonumber(timeline:GetSetting('timelineFrameRate'))
    assert(fps and fps > 0, '无法确认时间线帧率。')
    local plan = {}
    for track = 1, timeline:GetTrackCount('audio') do
        if not timeline:GetIsTrackLocked('audio', track) then
            for _, clip in ipairs(timeline:GetItemListInTrack('audio', track) or {}) do
                local media = clip:GetMediaPoolItem()
                if media and media:GetClipProperty('File Path') == source
                    and (not target or clip:GetUniqueId() == target.clip) then
                    local left, duration = clip_range(clip, fps)
                    plan[#plan + 1] = {clip = clip, marks = tools.plan(list, fps, left, duration, mode)}
                end
            end
        end
    end
    assert(#plan > 0, '当前时间线的未锁定音轨里没有找到所选音乐。')
    local added, skipped, failed = 0, 0, 0
    for _, entry in ipairs(plan) do
        local existing = entry.clip:GetMarkers() or {}
        local written = {}
        for _, mark in ipairs(entry.marks) do
            if existing[mark.frame] then
                skipped = skipped + 1
            elseif entry.clip:AddMarker(mark.frame, mark.color, '拍点 ' .. mark.index, title, 1, 'DaFenQi.IBT') then
                written[#written + 1] = mark
            else
                failed = failed + 1
            end
        end
        local actual = entry.clip:GetMarkers() or {}
        for _, mark in ipairs(written) do
            if actual[mark.frame] and actual[mark.frame].customData == 'DaFenQi.IBT' then
                added = added + 1
            else
                failed = failed + 1
            end
        end
    end
    items.Context.Text = context_line()
    return string.format('已核对新增 %d 个标记。已有标记 %d 个，写入失败 %d 个。', added, skipped, failed)
end

local function detect(picked, selected, display)
    busy = true
    source, beats, regular, bpm, target = nil, nil, nil, nil, nil
    items.Context.Text = context_line()
    items.Source.Text = display or picked
    items.Status.Text = '正在检测音乐节拍…'
    update()
    local ok, detected = pcall(tools.detect, engine, picked)
    if ok then
        source, beats, target = picked, detected, selected
        bpm, regular = tools.grid(beats)
        items.Status.Text = '检测完成。选择拍点类型后即可生成。'
    else
        items.Status.Text = tostring(detected)
    end
    busy = false
    update()
end

function window.On.DetectTimeline.Clicked()
    if busy then return end
    local ok, path, selected, display = pcall(function()
        local project, timeline = details()
        assert(timeline, '请先打开要处理的时间线。')
        local audio, track
        for _, item in ipairs(timeline:GetSelectedClips() or {}) do
            local identity = item:GetTrackTypeAndIndex()
            if identity and identity[1] == 'audio' then
                assert(not audio, '请在时间线上只选中一段音乐。')
                audio, track = item, identity[2]
            end
        end
        assert(audio, '请先在时间线上选中一段音乐。')
        assert(not timeline:GetIsTrackLocked('audio', track), '请先解锁选中音乐的音轨。')
        local media = audio:GetMediaPoolItem()
        local file = media and media:GetClipProperty('File Path')
        assert(type(file) == 'string' and file ~= '', '选中的片段没有可读取的本地音频文件。')
        local fps = tonumber(timeline:GetSetting('timelineFrameRate'))
        assert(fps and fps > 0, '无法确认时间线帧率。')
        local _, _, first, last = clip_range(audio, fps)
        return file, {project = project:GetUniqueId(), timeline = timeline:GetUniqueId(),
            clip = audio:GetUniqueId(), first = first, last = last},
            string.format('A%d  ·  %s', track, audio:GetName())
    end)
    if not ok then
        source, beats, regular, bpm, target = nil, nil, nil, nil, nil
        items.Source.Text = '请在时间线选中一段音乐。'
        items.Status.Text = tostring(path)
        update()
        return
    end
    detect(path, selected, display)
end

function window.On.Choose.Clicked()
    if busy then return end
    local picked = fusion:RequestFile()
    if type(picked) == 'string' and picked ~= '' then detect(picked) end
end

function window.On.Create.Clicked()
    if busy or not beats then return end
    local mode = selectedMode
    local list = items.Regular.Checked and regular or beats
    busy = true
    update()
    local ok, message = pcall(function()
        if mode == 3 then
            local audible = audible_beats(list, true)
            assert(#audible > 0, '选中范围内没有可导出的拍点。')
            local folder = fusion:RequestDir(source:match('^(.*)/[^/]+$'))
            if type(folder) ~= 'string' or folder == '' then return '已取消导出。' end
            local name = source:match('[^/]+$'):gsub('%.[^.]+$', '')
            local base = folder:gsub('/+$', '') .. '/' .. name .. '_拍子'
            local output, suffix = base .. '.wav', 2
            local existing = io.open(output, 'rb')
            while existing do
                existing:close()
                output = base .. ' ' .. suffix .. '.wav'
                suffix = suffix + 1
                existing = io.open(output, 'rb')
            end
            tools.write_clicks(output, audible)
            return target and '已保存拍子音频。将它与选中片段的开头对齐即可。'
                or '已保存拍子音频。将它与原音乐的开头对齐即可。'
        end
        return write_markers(list, mode)
    end)
    items.Status.Text = ok and message or tostring(message)
    busy = false
    update()
end

for index, id in ipairs(modeButtons) do
    local mode = index - 1
    window.On[id].Clicked = function()
        selectedMode = mode
        update()
    end
end
window.On.Regular.Toggled = update
window.On[windowID].Close = function() dispatcher:ExitLoop() end
update()
window:Show()
dispatcher:RunLoop()
window:Hide()
