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

function M.detect(engine, path)
    local temp = M.handle('/usr/bin/mktemp -d /private/tmp/dafenqi-beats.XXXXXXXX'):match('^[^\r\n]+')
    assert(temp and temp:match('^/private/tmp/dafenqi%-beats%.%w+$'), '无法创建临时音频目录。')
    local wave = temp .. '/track.wav'
    local notes = temp .. '/track.txt'
    local ok, result = pcall(function()
        local output = M.handle('/usr/bin/afconvert -f WAVE -d LEI16@22050 -c 1 ' .. M.quote(path) .. ' ' .. M.quote(wave))
        local converted = io.open(wave, 'rb')
        assert(converted, '无法解码选择的音频文件。' .. output:sub(-220))
        converted:close()
        output = M.handle(M.quote(engine) .. ' ' .. M.quote(wave) .. ' ' .. M.quote(notes))
        local file = assert(io.open(notes, 'r'), '重拍识别失败。' .. output:sub(-220))
        local beats, downbeats, indices = {}, {}, {}
        for line in file:lines() do
            local time, flag = line:match('^(%S+) ([01])$')
            local t = tonumber(time)
            if t and t >= 0 and t < math.huge and (#beats == 0 or t > beats[#beats]) then
                beats[#beats + 1] = t
                if flag == '1' then
                    downbeats[#downbeats + 1] = t
                    indices[#indices + 1] = #beats
                end
            end
        end
        file:close()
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
