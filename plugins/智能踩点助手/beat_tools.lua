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

-- Re-anchor only predicted bar starts. Preserve the model's timing unless
-- the editor explicitly supplies a fixed tempo. Never insert missing bars.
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

local silence = string.rep('\0', 8192)

local function integer(n, size)
    local bytes = {}
    for i = 1, size do
        bytes[i] = string.char(n % 256)
        n = math.floor(n / 256)
    end
    return table.concat(bytes)
end

function M.write_clicks(path, beats)
    local rate, size = 44100, 1102
    local samples = math.ceil(beats[#beats] * rate) + size + 1
    assert(samples * 2 + 36 < 2 ^ 32, '音频长度超过 WAV 文件限制。')
    local probe = io.open(path, 'rb')
    if probe then probe:close(); error('请使用尚不存在的文件名。') end
    local file = assert(io.open(path, 'wb'), '无法创建拍子音频。')
    local function write(bytes) assert(file:write(bytes), '写入拍子音频失败。') end
    local ok, err = pcall(function()
        write('RIFF' .. integer(36 + samples * 2, 4) .. 'WAVEfmt ' .. integer(16, 4)
            .. integer(1, 2) .. integer(1, 2) .. integer(rate, 4) .. integer(rate * 2, 4)
            .. integer(2, 2) .. integer(16, 2) .. 'data' .. integer(samples * 2, 4))
        local click = {}
        for i = 0, size - 1 do
            local sample = math.floor(18000 * math.sin(2 * math.pi * 1400 * i / rate) * (1 - i / size) ^ 3)
            click[#click + 1] = integer(sample, 2)
        end
        click = table.concat(click)
        local position = 0
        local function pad(target)
            local bytes = (target - position) * 2
            while bytes > 0 do
                local chunk = math.min(bytes, #silence)
                write(silence:sub(1, chunk))
                bytes = bytes - chunk
            end
            position = target
        end
        for _, beat in ipairs(beats) do
            local start = math.floor(beat * rate + 0.5)
            if start >= position then
                pad(start)
                write(click)
                position = position + size
            end
        end
        pad(samples)
        assert(file:flush(), '无法写完拍子音频。')
    end)
    local closed = file:close()
    if not ok or not closed then
        os.remove(path)
        error(ok and '无法保存拍子音频。' or err, 0)
    end
end

return M
