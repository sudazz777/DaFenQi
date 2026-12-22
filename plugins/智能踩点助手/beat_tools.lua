local M = {}

function M.quote(text)
    return "'" .. text:gsub("'", "'\\''") .. "'"
end

function M.handle(command)
    local pipe = assert(io.popen(command .. ' 2>&1', 'r'))
    local output = pipe:read('*a')
    local status = pipe:close()
    return output, status
end

-- A compound has no file path. Read its edits without opening or decomposing it.
function M.music_source(clip, fps)
    local media = clip:GetMediaPoolItem()
    local path = media and media:GetClipProperty('File Path')
    if type(path) == 'string' and path ~= '' then return path end
    local compound = clip.GetCompoundClip and clip:GetCompoundClip()
    assert(compound, '找不到源文件。请检查媒体是否在线，或选择原始音乐片段。')
    local rate = tonumber(media and media:GetClipProperty('FPS')) or fps
    assert(math.abs(rate - fps) < 0.01, '复合片段帧率不同，请进入片段选择原始音乐。')
    local start = compound:GetStartFrame()
    local edits, song = {}, nil
    for track = 1, compound:GetTrackCount('audio') do
        if compound:GetIsTrackEnabled('audio', track) then
            for _, part in ipairs(compound:GetItemListInTrack('audio', track) or {}) do
                local pool = part:GetMediaPoolItem()
                -- Resolve lists crossfades as separate items without source frames.
                if part:GetClipEnabled() and (pool or part:GetSourceStartFrame() ~= nil) then
                    local file = pool and pool:GetClipProperty('File Path')
                    assert(type(file) == 'string' and file ~= '', '复合片段含嵌套或离线素材。请进入片段选择原音乐。')
                    assert(not song or song == file, '复合片段含多首音乐。请进入片段只选一首。')
                    song = file
                    local speed = part:GetSpeed() or {}
                    local left, length = part:GetLeftOffset(true), part:GetDuration(true)
                    assert(math.abs((tonumber(speed.Percentage) or 0)-100) < 0.0001
                        and not speed.Reverse and not speed.ReverseSpeed and left and left >= 0
                        and length and length > 0, '复合片段内有变速或无法定位的音乐，请选择原始片段。')
                    -- Source time can include transition handles. Offsets refer to the edit.
                    edits[#edits+1] = {at=part:GetStart(true)-start, left=left, length=length}
                end
            end
        end
    end
    assert(song, '复合片段内没有可用的音乐，请检查音轨是否启用。')
    table.sort(edits, function(a,b) return a.at < b.at end)
    local cursor = 0
    local signature = {compound:GetUniqueId(), tostring(fps)}
    for _, e in ipairs(edits) do
        assert(math.abs(e.at-cursor) < 0.01, '复合片段有重叠或空隙，请进入片段选择原音乐。')
        cursor = e.at + e.length
        signature[#signature+1] = string.format('%.6f/%.6f/%.6f',e.at,e.left,e.length)
    end
    assert(math.abs(cursor-(compound:GetEndFrame()-start)) <= 0.51,
        '复合片段的音乐没有铺满，请进入片段选择原音乐。')
    return song, table.concat(signature, ':'), edits
end

function M.remap(beats, flags, edits, fps)
    local mapped, down = {}, {}
    for _, e in ipairs(edits) do
        for i, time in ipairs(beats) do
            local offset = time*fps - e.left
            if offset >= 0 and offset < e.length then
                mapped[#mapped+1] = (e.at+offset)/fps
                down[#mapped] = flags[i]
            end
        end
    end
    return mapped, down
end

function M.detect(engine, path, edits, fps)
    local temp = M.handle('/usr/bin/mktemp -d /private/tmp/dafenqi-beats.XXXXXXXX'):match('^[^\r\n]+')
    assert(temp and temp:match('^/private/tmp/dafenqi%-beats%.%w+$'), '无法创建临时音频目录。')
    local wave = temp .. '/track.wav'
    local notes = temp .. '/track.txt'
    local ok, result = pcall(function()
        local output = M.handle('/usr/bin/afconvert -f WAVE -d LEI16@22050 -c 1 ' .. M.quote(path) .. ' ' .. M.quote(wave))
        local converted = io.open(wave, 'rb')
        assert(converted, '无法解码音乐。请检查源文件是否在线或改用 WAV。')
        converted:close()
        output = M.handle(M.quote(engine) .. ' ' .. M.quote(wave) .. ' ' .. M.quote(notes))
        local file = assert(io.open(notes, 'r'), '重拍识别失败。请检查助手安装是否完整。')
        local beats, flags, downbeats, indices = {}, {}, {}, {}
        for line in file:lines() do
            local time, flag = line:match('^(%S+) ([01])$')
            local t = tonumber(time)
            if t and t >= 0 and t < math.huge and (#beats == 0 or t > beats[#beats]) then
                beats[#beats + 1] = t
                flags[#beats] = flag == '1'
            end
        end
        file:close()
        if edits then beats, flags = M.remap(beats, flags, edits, fps) end
        for i, time in ipairs(beats) do
            if flags[i] then
                downbeats[#downbeats+1] = time
                indices[#indices+1] = i
            end
        end
        assert(#beats >= 2, '未检测到足够的拍点，请换一段音乐。')
        assert(#downbeats > 0, '没有识别到小节第一拍，未创建标记。')
        return {times = downbeats, indices = indices, bpm = M.tempo(beats)}
    end)
    os.remove(notes)
    os.remove(wave)
    if not os.remove(temp) then M.handle('/bin/rmdir ' .. M.quote(temp)) end
    if not ok then error(result, 0) end
    return result
end

-- Use several intervals to reduce quantisation error at the 50 Hz model rate.
function M.tempo(beats)
    local span = math.min(16, math.max(1, math.floor(#beats / 2)))
    local intervals = {}
    for i = span+1, #beats do intervals[#intervals+1] = (beats[i]-beats[i-span])/span end
    table.sort(intervals)
    return math.max(1, math.floor(60 / intervals[math.ceil(#intervals/2)] + 0.5))
end

local colors = {'Blue', 'Cyan', 'Green', 'Yellow', 'Red', 'Pink', 'Purple', 'Fuchsia'}

-- Timecode labels use nominal FPS. Subtract the start label before adding the
-- timeline's actual start frame, including for drop-frame and midnight rollover.
function M.playhead(timeline, fps)
    local nominal = math.floor(fps + 0.5)
    local start, current = timeline:GetStartTimecode() or '', timeline:GetCurrentTimecode() or ''
    local setting = tostring(timeline:GetSetting('timelineDropFrameTimecode'))
    local df = setting == '1' or setting == 'true' or (start .. current):find(';')
    assert(not df or nominal % 30 == 0, '无法确认丢帧时间码。')
    local drop = df and nominal / 15 or 0
    local function frames(tc)
        local h, m, s, f = tc:match('^(%d+):(%d+):(%d+)[:;](%d+)$')
        assert(h and tonumber(m) < 60 and tonumber(s) < 60 and tonumber(f) < nominal,
            '无法读取播放头时间码。')
        local minutes = tonumber(h) * 60 + tonumber(m)
        return (minutes * 60 + tonumber(s)) * nominal + tonumber(f)
            - drop * (minutes - math.floor(minutes / 10))
    end
    local day = nominal * 86400 - drop * 1296
    return timeline:GetStartFrame() + (frames(current) - frames(start)) % day, current
end

-- Score whole-bar periods by both adjacent gaps and phase across the song.
-- A dense cluster of extra predictions should not set the bar length.
function M.fit_bars(times, estimate)
    if #times < 3 then return nil end
    local best, score = nil, -math.huge
    local tau = 2 * math.pi
    for _, meter in ipairs({4, 3, 2, 6}) do
        for bpm = 45, 210 do
            local period = 60 * meter / bpm
            local tolerance = math.min(0.10, period * 0.06)
            local count = 0
            for i=2,#times do
                local error = math.abs(times[i]-times[i-1]-period)
                if error < tolerance then count = count + 1 - (error/tolerance)^2 end
            end
            if count > 0 then
                local x, y = 0, 0
                for _, time in ipairs(times) do
                    local angle = tau * (time % period) / period
                    x, y = x + math.cos(angle), y + math.sin(angle)
                end
                local coherence = math.sqrt(x*x + y*y) / #times
                local value = count/(#times-1) + 0.65*coherence
                    - 0.12*math.abs(math.log(bpm/estimate))
                if value > score then
                    score = value
                    best = {period=period, meter=meter, bpm=bpm,
                        origin=math.atan2(y,x)*period/tau}
                end
            end
        end
    end
    if not best then return nil end
    -- Refine the origin using only peaks near the winning phase.
    local offsets = {}
    for _,time in ipairs(times) do
        local d = (time-best.origin+best.period/2)%best.period-best.period/2
        if math.abs(d) <= math.min(0.15,best.period/5) then offsets[#offsets+1]=d end
    end
    if #offsets < 2 then return nil end
    table.sort(offsets)
    best.origin = best.origin + offsets[math.ceil(#offsets/2)]
    return best
end

function M.steady_grid(fit, duration, anchor, tempo)
    local period = tempo and 60*fit.meter/tempo or fit.period
    local origin = anchor or fit.origin
    local result = {}
    -- Round each absolute position only in plan(), never round the period.
    for i=math.ceil(-origin/period-1e-9), math.ceil((duration-origin)/period-1e-9)-1 do
        result[#result+1] = math.max(0,origin+i*period)
    end
    return result
end

-- Without a fixed tempo, keep the original relative downbeat times.
function M.align(times, indices, anchor, tempo)
    local nearest = 1
    for i, t in ipairs(times) do
        if math.abs(t-anchor) < math.abs(times[nearest]-anchor) then nearest = i end
    end
    local result = {}
    for i, t in ipairs(times) do
        local delta = tempo and (indices[i]-indices[nearest])*60/tempo or t-times[nearest]
        result[i] = anchor+delta
    end
    return result
end

function M.plan(beats, fps, sourceFrames)
    local result, used = {}, {}
    for index, beat in ipairs(beats) do
        local frame = math.floor(beat * fps + 0.5)
        if frame >= 0 and frame < sourceFrames and not used[frame] then
            used[frame] = true
            result[#result + 1] = {frame = frame, color = colors[(index - 1) % #colors + 1], index = index}
        end
    end
    return result
end

return M
