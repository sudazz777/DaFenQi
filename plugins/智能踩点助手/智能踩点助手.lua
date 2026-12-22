-- DaFenQi Plugin Version: 1.3.2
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
local engine = directory .. 'beat-this'
local dispatcher = bmd.UIDispatcher(ui)
local theme = [[
    QWidget {background:#1b1e24;color:#e6e9ef;font-size:13px;}
    QLabel {background:transparent;}
    QPushButton {background:#303746;border:1px solid #475064;border-radius:5px;
        padding:6px 8px;min-height:20px;}
    QPushButton:hover {border-color:#78a4c9;}
    QPushButton:checked {background:#644e91;border-color:#a590ce;color:white;font-weight:600;}
    QPushButton:disabled {color:#abb4c5;background:#262b35;border-color:#353c4a;}
    QCheckBox {spacing:8px;}
]]
local primary = [[QPushButton {background:#644e91;border:1px solid #9077bf;
    border-radius:5px;color:white;font-weight:600;}
    QPushButton:hover {background:#745ca3;}
    QPushButton:disabled {background:#262b35;color:#abb4c5;border-color:#353c4a;}]]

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
local windowHeight = 458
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
        ui:Button{ID = 'Drum', Text = '设播放头为鼓点', Checkable = true, Weight = 0},
    },
    ui:HGroup{Spacing = 6, Weight = 0,
        ui:Label{Text = 'BPM', Weight = 0},
        ui:LineEdit{ID = 'Tempo', PlaceholderText = '自动', Weight = 1,
            StyleSheet = 'background:#242c39;border:1px solid #475064;border-radius:4px;padding:6px;'},
        ui:Label{ID = 'Anchor', Text = '未定位', Weight = 1},
    },
    ui:HGroup{Spacing = 12, Weight = 0,
        ui:CheckBox{ID = 'Regular', Text = '假定拍子无变化', Checked = true, Weight = 1},
        ui:CheckBox{ID = 'Sync', Text = '同步同一音乐的所有片段', Checked = true, Weight = 1},
    },
    ui:Label{ID = 'Stats', Text = 'BPM —     ·     重拍 —',
        StyleSheet = 'color:#a5d4ef;font-size:14px;font-weight:600;', Weight = 0},
    ui:VGap{0, 1},
    ui:Button{ID = 'Create', Text = '创建标记', StyleSheet = primary, Enabled = false, Weight = 0},
    ui:Label{ID = 'Status', Text = '选中时间线上的音乐后，点击「识别时间线」。', TextFormat = 'PlainText',
        StyleSheet = 'background:#242c39;border:1px solid #3b4659;border-radius:6px;padding:8px;',
        MinimumSize = {0, 82}, WordWrap = true, Weight = 0},
})
window:SetAttribute('WA_QuitOnClose', false)
local items = window:GetItems()
local fit, regular
local source, beats, indices, bpm, target, anchor
local busy = false

local function show_error(reason)
    local message = tostring(reason):gsub('^.-%.lua:%d+:%s*', '')
    if not message:find('[\128-\255]') or #message > 192 then
        print(title .. ' ' .. tostring(reason))
        message = '操作未完成，请重新识别音乐。详细信息见工作区控制台。'
    end
    items.Status.Text = message
end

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
    local right = tonumber(clip:GetRightOffset(true))
    assert(right and right >= 0, '无法确认音乐可延长的范围。')
    return left + duration + right, first, last
end

local function audible_beats(list, relative)
    local audible = {}
    for _, beat in ipairs(list) do
        if beat >= target.first and beat < target.last then
            audible[#audible + 1] = relative and beat - target.first or beat
        end
    end
    return audible
end

local function drum_tempo()
    local text = items.Tempo.Text:match('^%s*(.-)%s*$')
    if text == '' then return nil end
    local value = tonumber(text)
    assert(value and value > 0 and value % 1 == 0, '请输入正整数 BPM，或留空使用自动值。')
    return value
end

local function update()
    items.DetectTimeline.Enabled = not busy
    items.Create.Enabled = not busy and beats ~= nil
    local drum = anchor ~= nil
    items.Regular.Enabled = not busy
    items.Drum.Text = drum and '恢复自动定位' or '设播放头为鼓点'
    items.Drum.Enabled = not busy and target ~= nil
    items.Drum.Checked = drum
    items.Tempo.Enabled = not busy and drum
    local auto = items.Regular.Checked and fit and fit.bpm or bpm
    items.Tempo.PlaceholderText = auto and string.format('自动 %d',auto) or '自动'
    items.Anchor.Text = drum and ('鼓点  ' .. anchor.timecode) or '鼓点未定位'
    items.Sync.Enabled = not busy
    local fixed = items.Regular.Checked and fit
    local list = fixed and regular or beats
    if drum then
        items.Stats.Text = fixed and string.format('自动 BPM %d     ·     每 %d 拍一个重拍', fit.bpm, fit.meter)
            or string.format('自动 BPM %d     ·     留空保留原始间距', bpm)
    elseif bpm then
        items.Stats.Text = string.format('BPM %d     ·     整首 %d 个重拍', fixed and fit.bpm or bpm, #list)
            .. string.format('     ·     识别选段 %d 个重拍', #audible_beats(list))
    else
        items.Stats.Text = 'BPM —     ·     重拍 —'
    end
end

local function matching_clip()
    local project, timeline = details()
    assert(timeline and target and project:GetUniqueId() == target.project
        and timeline:GetUniqueId() == target.timeline, '当前工程或时间线已切换，请重新识别音乐。')
    local fps = tonumber(timeline:GetSetting('timelineFrameRate'))
    assert(fps and fps > 0, '无法确认时间线帧率。')
    for track = 1, timeline:GetTrackCount('audio') do
        for _, clip in ipairs(timeline:GetItemListInTrack('audio', track) or {}) do
            if clip:GetUniqueId() == target.clip then
                assert(not timeline:GetIsTrackLocked('audio', track), '请先解锁音乐所在音轨。')
                local file, signature = tools.music_source(clip, fps)
                assert(file == source and signature == target.signature and fps == target.fps,
                    '音乐或内部剪口已变化，请重新识别。')
                local frames, first = clip_range(clip, fps)
                return clip, fps, frames, first, timeline
            end
        end
    end
    error('找不到已识别的片段，请重新选中音乐并识别。')
end

local function write_clip(clip, marks)
    local existing = assert(clip:GetMarkers(), '无法读取已有标记。')
    local added, skipped, failed = 0, 0, 0
    local written = {}
    for _, mark in ipairs(marks) do
        if existing[mark.frame] then
            skipped = skipped + 1
        elseif clip:AddMarker(mark.frame, mark.color, '重拍 ' .. mark.index, title, 1, 'DaFenQi.BeatThis') then
            written[#written + 1] = mark
        else
            failed = failed + 1
        end
    end
    local actual = clip:GetMarkers() or {}
    for _, mark in ipairs(written) do
        if actual[mark.frame] and actual[mark.frame].customData == 'DaFenQi.BeatThis' then
            added = added + 1
        else
            failed = failed + 1
        end
    end
    return added, skipped, failed
end

local function write_markers()
    local clip, fps, frames, _, timeline = matching_clip()
    assert(not anchor or anchor.fps == fps, '请重新定位鼓点。')
    local tempo = anchor and drum_tempo()
    assert(not tempo or tempo <= fps * 60, 'BPM 过高。')
    local list = beats
    if items.Regular.Checked and fit then
        list = tools.steady_grid(fit, frames/fps, anchor and anchor.frame/fps, tempo)
    elseif anchor then
        list = tools.align(beats, indices, anchor.frame/fps, tempo)
    end
    -- TimelineItem markers use source frames, including trimmed handles.
    local marks = tools.plan(list, fps, frames)
    local clips, excluded = {clip}, 0
    if items.Sync.Checked then
        for track = 1, timeline:GetTrackCount('audio') do
            local locked = timeline:GetIsTrackLocked('audio', track)
            for _, other in ipairs(timeline:GetItemListInTrack('audio', track) or {}) do
                if other:GetUniqueId() ~= target.clip then
                    local readable, file, signature = pcall(tools.music_source, other, fps)
                    if readable and file == source and signature == target.signature then
                        local ok, length = pcall(clip_range, other, fps)
                        if not locked and ok and math.abs(length - frames) <= 0.51 then
                            clips[#clips + 1] = other
                        else
                            excluded = excluded + 1
                        end
                    end
                end
            end
        end
    end
    local added, skipped, failed = 0, 0, 0
    for _, item in ipairs(clips) do
        local a, b, c = write_clip(item, marks)
        added, skipped, failed = added + a, skipped + b, failed + c
    end
    items.Context.Text = context_line()
    return string.format('%d 段音乐，新增 %d 个，已有 %d 个，失败 %d 个。', #clips, added, skipped, failed)
        .. (excluded > 0 and string.format('跳过锁定或不兼容片段 %d 段。', excluded) or '')
end

function window.On.Drum.Clicked()
    if busy or not target then return end
    if anchor then
        anchor = nil
        items.Tempo.Text = ''
        items.Status.Text = '已恢复自动定位。'
        update()
        return
    end
    local ok, result = pcall(function()
        local clip, fps, _, first, timeline = matching_clip()
        local position, tc = tools.playhead(timeline, fps)
        local offset = position - clip:GetStart(true)
        assert(offset >= 0 and offset < clip:GetDuration(true),
            '请把播放头放在已识别音乐片段的鼓点上。')
        return {frame = math.floor(first * fps + offset + 0.5), timecode = tc, fps = fps}
    end)
    if ok then
        anchor = result
        items.Status.Text = '已将最近的重拍对准播放头。可修改 BPM，再点「创建标记」。'
    else
        anchor = nil
        show_error(result)
    end
    update()
end

local function reset_source()
    source, beats, indices, bpm, target, anchor = nil, nil, nil, nil, nil, nil
    fit, regular = nil, nil
    items.Tempo.Text = ''
    items.Tempo.PlaceholderText = '自动'
end

local function detect(picked, selected, display)
    busy = true
    reset_source()
    items.Context.Text = context_line()
    items.Source.Text = display
    items.Status.Text = 'Beat This! Small 正在识别每小节第一拍…'
    update()
    local ok, detected = pcall(tools.detect, engine, picked, selected.edits, selected.fps)
    if ok then
        source, beats, target = picked, detected.times, selected
        bpm, indices = detected.bpm, detected.indices
        fit = tools.fit_bars(beats,bpm)
        regular = fit and tools.steady_grid(fit,selected.duration)
        items.Status.Text = items.Regular.Checked and not fit and '重拍不足以推算稳定间距，保留原始重拍。'
            or '已识别小节第一拍。创建标记前可校准。已有标记将保留。'
    else
        show_error(detected)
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
        local fps = tonumber(timeline:GetSetting('timelineFrameRate'))
        assert(fps and fps > 0, '无法确认时间线帧率。')
        local file, signature, edits = tools.music_source(audio, fps)
        local frames, first, last = clip_range(audio, fps)
        return file, {project = project:GetUniqueId(), timeline = timeline:GetUniqueId(),
            clip = audio:GetUniqueId(), signature = signature, edits = edits, fps = fps, duration = frames/fps, first = first, last = last},
            string.format('A%d  ·  %s%s', track, edits and ('复合音乐（' .. #edits .. ' 段）  ·  ') or '', audio:GetName())
    end)
    if not ok then
        reset_source()
        items.Source.Text = '尚未识别音乐。'
        show_error(path)
        update()
        return
    end
    detect(path, selected, display)
end

function window.On.Create.Clicked()
    if busy or not beats then return end
    busy = true
    update()
    local ok, message = pcall(write_markers)
    if ok then items.Status.Text = message else show_error(message) end
    busy = false
    update()
end

function window.On.Regular.Toggled()
    if beats then
        items.Status.Text = items.Regular.Checked and
            (fit and '按固定重拍间隔排列，已有标记将保留。' or '重拍不足，保留原始重拍。')
            or '使用 AI 原始重拍间距。已有标记将保留。'
    end
    update()
end
window.On[windowID].Close = function() dispatcher:ExitLoop() end
update()
window:Show()
dispatcher:RunLoop()
window:Hide()
