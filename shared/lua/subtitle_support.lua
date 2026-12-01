local function frame_formatter(timeline)
    local rate = tonumber(tostring(timeline:GetSetting('timelineFrameRate')):match('^%d+%.?%d*'))
    local h, m, s, separator, f = (timeline:GetStartTimecode() or ''):match(
        '^(%d+):(%d+):(%d+)([:;])(%d+)$')
    local start = timeline:GetStartFrame()
    if not rate or rate < 1 or not h or not start then return nil end

    local fps = math.floor(rate + 0.5)
    local drop = 0
    local dropSetting = tostring(timeline:GetSetting('timelineDropFrameTimecode'))
    if separator == ';' or dropSetting == '1' or dropSetting == 'true' then
        if fps % 30 ~= 0 then return nil end
        drop = fps / 15
    end
    local startMinute = tonumber(h) * 60 + tonumber(m)
    local offset = (startMinute * 60 + tonumber(s)) * fps + tonumber(f)
    offset = offset - drop * (startMinute - math.floor(startMinute / 10)) - start
    local tenMinutes = fps * 600 - 9 * drop
    return function(frame)
        local position = math.floor(frame + offset) % (144 * tenMinutes)
        if drop > 0 then
            local skipped = math.max(0, math.floor((position % tenMinutes - drop) / (60 * fps - drop)))
            position = position + drop * (9 * math.floor(position / tenMinutes) + skipped)
        end
        return string.format('%02d:%02d:%02d%s%02d', math.floor(position / (3600 * fps)),
            math.floor(position / (60 * fps)) % 60, math.floor(position / fps) % 60,
            drop > 0 and ';' or ':', position % fps)
    end
end

local function quote(path)
    return "'" .. path:gsub("'", "'\\''") .. "'"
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

