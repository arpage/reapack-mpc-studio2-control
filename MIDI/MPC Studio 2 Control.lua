-- @description MPC Studio 2 Control
-- @author arpage
-- @version 1.0.0
-- @changelog Initial release
-- @link GitHub https://github.com/arpage/reapack-mpc-studio2-control
-- @about
--   # MPC Studio 2 Control
--
--   Maps every pad, button, the jog wheel and the touch strip of the Akai MPC
--   Studio mk2 to REAPER actions, with pad and button light feedback.
--
--   ## Setup
--
--   1. Quit the MPC software. It takes over the controller while it runs.
--   2. In Preferences > MIDI Inputs, enable the MPC Studio "Public" port for
--      control messages. In MIDI Outputs, enable the matching output.
--   3. Run "MPC Studio 2 Control" from the action list.
--
--   In EDIT mode, touch a control on the MPC to select it, then pick an action.
--   In LIVE mode, the controls run what you assigned.

local r = reaper
local TITLE = "MPC Studio 2 Control"
local EXT = "MPCStudio2Control"
local MAIN_SECTION, MIDI_SECTION = 0, 32060

------------------------------------------------------------------------------
-- Controller description
-- Buttons: channel 1 notes. LEDs: channel 1 CC with the same number.
-- Pads: channel 10 notes. LEDs: SysEx F0 47 47 4A 65 00 04 <pad> <r> <g> <b> F7.
-- Source: github.com/bcrowe306/MPC-Studio-Mk2-Midi-Sysex-Charts
------------------------------------------------------------------------------

local PAD_NOTES = {37, 36, 42, 82, 40, 38, 46, 44, 48, 47, 45, 43, 49, 55, 51, 53}
local PAD_BY_NOTE = {}
for i, note in ipairs(PAD_NOTES) do PAD_BY_NOTE[note] = i end

local CC_JOG, CC_STRIP, NOTE_SHIFT, NOTE_TOUCH = 100, 33, 49, 78
local STRIP_LEDS = {57, 58, 59, 60, 61, 62, 63, 64, 65}
local BANKS = {"A", "B", "C", "D", "E", "F", "G", "H"}

-- led: 1 = one colour (0 off, 1 dim, 2 full)
--      2 = two colours (0 off, 1/2 dim, 3/4 full)
local GRID = {
  {"n0", "Touch Strip", 2}, {"strip", "Strip slide"}, {"n78", "Strip touch"},
  {"jogL", "Jog left"}, {"n111", "Jog press"}, {"jogR", "Jog right"},

  {"n52", "Main", 2}, {"n50", "Browse", 2}, {"n114", "Mode", 1},
  {"n13", "Track Select", 2}, {"n14", "Program Select", 2}, {"n75", "Automation R/W", 2},

  {"n49", "Shift", 2}, {"n67", "Undo", 2}, {"n122", "Copy", 2},
  {"n9", "Erase", 2}, {"n66", "Zoom", 2}, {"n79", "Tune", 2},

  {"n15", "TC On/Off", 1}, {"n12", "Quantize", 2}, {"n11", "Note Repeat", 2},
  {"n53", "Tap Tempo", 2}, {"n55", "-", 1}, {"n54", "+", 1},

  {"n39", "Full Level", 2}, {"n40", "16 Level", 2}, {"n4", "Pad Mute", 2},
  {"n42", "Sample Select", 2}, {"n33", "Sample Start", 2}, {"n34", "Sample End", 2},

  {"n35", "Pad Bank A/E", 2}, {"n36", "Pad Bank B/F", 2}, {"n37", "Pad Bank C/G", 2},
  {"n38", "Pad Bank D/H", 2}, {"n68", "<", 1}, {"n69", ">", 1},

  {"n71", "<<", 1}, {"n70", "Locate", 1}, {"n72", ">>", 1},
  {"n80", "Overdub", 1}, {"n73", "Rec", 1}, {"n81", "Stop", 1},

  {"n82", "Play", 1}, {"n83", "Play Start", 1},
}

local controls, by_id = {}, {}
local function add_control(id, name, led)
  local c = {id = id, name = name, led = led, note = tonumber(id:match("^n(%d+)$"))}
  controls[#controls + 1], by_id[id] = c, c
  return c
end
for _, g in ipairs(GRID) do add_control(g[1], g[2], g[3]) end
for i = 1, 16 do by_id["p" .. i] = {id = "p" .. i, name = "Pad " .. i, pad = i} end

------------------------------------------------------------------------------
-- State
------------------------------------------------------------------------------

local maps = {}          -- key -> {type=, id=, arg=, rep=, color=}
local cfg = {in_name = "", out_name = "", shift_mod = "1"}
local bank = 1
local view_shift = false -- layer shown in the window
local hw_shift = false   -- Shift held on the controller
local edit_mode = true
local visible = false
local selected = "p1"
local held = {}          -- control id -> {map=, key=, next=}
local flash = {}         -- control id -> time until which the window shows a press
local in_dev, out_dev
local last_seq
local detecting = false
local prompt             -- {key=, section=} while the action picker is open
local status, status_until = "", 0
local monitor = "No MIDI received yet"
local got_midi = false
local strip_value
local token
local quitting = false

local function say(text, secs)
  status, status_until = text, r.time_precise() + (secs or 6)
end

local function key_for(id, shift, b)
  local layer = shift and "S:" or "N:"
  if by_id[id] and by_id[id].pad then return layer .. BANKS[b or bank] .. ":" .. id end
  return layer .. id
end

------------------------------------------------------------------------------
-- Built-in functions (things a plain REAPER action can't do well)
------------------------------------------------------------------------------

local function sel_track() return r.GetSelectedTrack2(0, 0, true) end
local function nth_track(n) return r.GetTrack(0, (n or 1) - 1) end
local function clamp(v, lo, hi) return v < lo and lo or v > hi and hi or v end
local function db_to_gain(db) return db <= -149 and 0 or 10 ^ (db / 20) end
local function gain_to_db(g) return g < 1e-7 and -150 or 20 * math.log(g, 10) end

local function nudge_volume(db)
  local tr = sel_track()
  if not tr then return end
  local _, vol = r.GetTrackUIVolPan(tr)
  -- Below -60 dB, up steps to -60 and down steps to silence
  local new = gain_to_db(vol) + db
  if new < -60 then new = db > 0 and -60 or -150 end
  r.SetTrackUIVolume(tr, db_to_gain(math.min(new, 12)), false, true, 0)
end

local function nudge_pan(d)
  local tr = sel_track()
  if not tr then return end
  local _, _, pan = r.GetTrackUIVolPan(tr)
  r.SetTrackUIPan(tr, clamp(pan + d, -1, 1), false, true, 0)
end

-- Last touched track FX parameter. Take FX are not supported.
local function touched_param()
  local ok, tr_idx, fx, parm
  if r.GetTouchedOrFocusedFX then
    local item
    ok, tr_idx, item, _, fx, parm = r.GetTouchedOrFocusedFX(0)
    if not ok or item >= 0 then return end
  else
    local num
    ok, num, fx, parm = r.GetLastTouchedFX()
    if not ok or num >> 16 ~= 0 then return end
    tr_idx = num - 1
  end
  local tr = tr_idx < 0 and r.GetMasterTrack(0) or r.GetTrack(0, tr_idx)
  if tr then return tr, fx, parm end
end

local function nudge_param(d)
  local tr, fx, parm = touched_param()
  if not tr then return end
  local v = r.TrackFX_GetParamNormalized(tr, fx, parm)
  r.TrackFX_SetParamNormalized(tr, fx, parm, clamp(v + d, 0, 1))
end

local function volume_slider(get)
  return {
    set = function(v, done, arg)
      local tr = get(arg)
      if tr then r.SetTrackUIVolume(tr, db_to_gain(r.SLIDER2DB(v * 1000)), false, done, 0) end
    end,
    get = function(arg)
      local tr = get(arg)
      if not tr then return end
      local _, vol = r.GetTrackUIVolPan(tr)
      return clamp(r.DB2SLIDER(gain_to_db(vol)) / 1000, 0, 1)
    end,
  }
end

local AUTO_NAMES = {[0] = "Trim/Read", "Read", "Touch", "Write", "Latch", "Latch Preview"}
local maps_changed -- defined with the mapping file code

-- run(arg) for buttons; set(value 0..1, done, arg) and get(arg) for the strip.
-- on(arg) lights the control, exists(arg) turns it dark, rgb is the pad colour.
local FUNCS = {
  track_select = {name = "Select track", arg = "Track number",
    run = function(n) local t = nth_track(n); if t then r.SetOnlyTrackSelected(t) end end,
    on = function(n) local t = nth_track(n); return t and r.IsTrackSelected(t) end,
    exists = nth_track,
    rgb = function(n)
      local t = nth_track(n)
      local c = t and r.GetTrackColor(t) or 0
      if c == 0 then return 100, 100, 100 end
      local R, G, B = r.ColorFromNative(c & 0xFFFFFF)
      return R // 2, G // 2, B // 2
    end},
  track_mute = {name = "Toggle mute on track", arg = "Track number", exists = nth_track,
    run = function(n) local t = nth_track(n); if t then r.SetTrackUIMute(t, -1, 0) end end,
    on = function(n) local t = nth_track(n); return t and r.GetMediaTrackInfo_Value(t, "B_MUTE") > 0 end,
    rgb = function() return 127, 30, 0 end},
  track_solo = {name = "Toggle solo on track", arg = "Track number", exists = nth_track,
    run = function(n) local t = nth_track(n); if t then r.SetTrackUISolo(t, -1, 0) end end,
    on = function(n) local t = nth_track(n); return t and r.GetMediaTrackInfo_Value(t, "I_SOLO") > 0 end,
    rgb = function() return 127, 100, 0 end},
  track_arm = {name = "Toggle record arm on track", arg = "Track number", exists = nth_track,
    run = function(n) local t = nth_track(n); if t then r.SetTrackUIRecArm(t, -1, 0) end end,
    on = function(n) local t = nth_track(n); return t and r.GetMediaTrackInfo_Value(t, "I_RECARM") > 0 end,
    rgb = function() return 127, 0, 0 end},
  goto_marker = {name = "Go to marker", arg = "Marker number (in timeline order)",
    run = function(n) r.GoToMarker(0, n, true) end,
    exists = function(n) local _, count = r.CountProjectMarkers(0); return count >= n end,
    rgb = function() return 0, 80, 127 end},
  goto_region = {name = "Go to region", arg = "Region number (in timeline order)",
    run = function(n) r.GoToRegion(0, n, true) end,
    exists = function(n) local _, _, count = r.CountProjectMarkers(0); return count >= n end,
    rgb = function() return 0, 127, 60 end},
  play_start = {name = "Play from start of project",
    run = function() r.CSurf_GoStart(); r.OnPlayButton() end},
  auto_cycle = {name = "Cycle automation mode of selected tracks",
    run = function()
      local first = r.GetSelectedTrack2(0, 0, true)
      if not first then return end
      local mode = (r.GetTrackAutomationMode(first) + 1) % 5
      for i = 0, r.CountSelectedTracks2(0, true) - 1 do
        r.SetTrackAutomationMode(r.GetSelectedTrack2(0, i, true), mode)
      end
      say("Automation mode: " .. AUTO_NAMES[mode])
    end,
    on = function() local t = sel_track(); return t and r.GetTrackAutomationMode(t) > 1 end},
  vol_up = {name = "Selected track volume +1 dB", run = function() nudge_volume(1) end},
  vol_down = {name = "Selected track volume -1 dB", run = function() nudge_volume(-1) end},
  pan_left = {name = "Selected track pan left", run = function() nudge_pan(-0.05) end},
  pan_right = {name = "Selected track pan right", run = function() nudge_pan(0.05) end},
  fx_up = {name = "Last touched FX parameter +1%", run = function() nudge_param(0.01) end},
  fx_down = {name = "Last touched FX parameter -1%", run = function() nudge_param(-0.01) end},

  s_volume = {name = "Selected track volume", slider = volume_slider(sel_track)},
  s_trackvol = {name = "Volume of track", arg = "Track number", slider = volume_slider(nth_track)},
  s_master = {name = "Master volume", slider = volume_slider(function() return r.GetMasterTrack(0) end)},
  s_pan = {name = "Selected track pan", slider = {
    set = function(v, done)
      local tr = sel_track()
      -- 64 of 127 is the middle of the strip, so make it exactly centre
      local pan = math.abs(v - 64 / 127) < 0.012 and 0 or v * 2 - 1
      if tr then r.SetTrackUIPan(tr, pan, false, done, 0) end
    end,
    get = function()
      local tr = sel_track()
      if not tr then return end
      local _, _, pan = r.GetTrackUIVolPan(tr)
      return (pan + 1) / 2
    end}},
  s_fx = {name = "Last touched FX parameter", slider = {
    set = function(v)
      local tr, fx, parm = touched_param()
      if tr then r.TrackFX_SetParamNormalized(tr, fx, parm, v) end
    end,
    get = function()
      local tr, fx, parm = touched_param()
      return tr and clamp(r.TrackFX_GetParamNormalized(tr, fx, parm), 0, 1)
    end}},
  s_rate = {name = "Play rate (0.5x to 2x)", slider = {
    set = function(v) r.CSurf_OnPlayRateChange(2 ^ clamp((v * 127 - 64) / 63, -1, 1)) end,
    get = function() return clamp((math.log(r.Master_GetPlayRate(0), 2) * 63 + 64) / 127, 0, 1) end}},
}

local STRIP_CYCLE = {"s_volume", "s_pan", "s_fx", "s_master"}
FUNCS.strip_next = {name = "Touch strip: next target", run = function()
  local cur, idx = maps["N:strip"], 0
  for i, id in ipairs(STRIP_CYCLE) do if cur and cur.id == id then idx = i end end
  local id = STRIP_CYCLE[idx % #STRIP_CYCLE + 1]
  maps["N:strip"] = {type = "func", id = id}
  maps_changed()
  say("Touch strip: " .. FUNCS[id].name)
end}
for i, name in ipairs(BANKS) do
  FUNCS["bank_" .. name] = {name = "Pad bank " .. name,
    run = function() bank = i end, on = function() return bank == i end}
end

local FUNC_MENU = {
  {"Tracks", {"track_select", "track_mute", "track_solo", "track_arm", "auto_cycle"}},
  {"Selected track", {"vol_up", "vol_down", "pan_left", "pan_right"}},
  {"FX parameter", {"fx_up", "fx_down"}},
  {"Navigation", {"goto_marker", "goto_region", "play_start"}},
  {"Pad bank", {"bank_A", "bank_B", "bank_C", "bank_D", "bank_E", "bank_F", "bank_G", "bank_H"}},
  {"Touch strip", {"strip_next"}},
}
local SLIDER_MENU = {{nil, {"s_volume", "s_pan", "s_fx", "s_master", "s_trackvol", "s_rate"}}}

------------------------------------------------------------------------------
-- Actions
------------------------------------------------------------------------------

local function command_id(m)
  return tonumber(m.id) or r.NamedCommandLookup(m.id)
end

-- Script and custom action numbers change between sessions, so save their names.
local function stable_id(cmd)
  local name = r.ReverseNamedCommandLookup(cmd)
  return name and name ~= "" and "_" .. name or tostring(cmd)
end

local name_cache = {}
local function map_name(m)
  if not m then return "" end
  if m.type == "func" then
    local f = FUNCS[m.id]
    return f and f.name .. (f.arg and " " .. (m.arg or 1) or "") or "Unknown function"
  end
  local cache_key = m.type .. m.id
  if name_cache[cache_key] then return name_cache[cache_key] end
  local section = m.type == "midi" and MIDI_SECTION or MAIN_SECTION
  local cmd, text = command_id(m), nil
  if cmd ~= 0 then
    if r.kbd_getTextFromCmd then
      text = r.kbd_getTextFromCmd(cmd, r.SectionFromUniqueID(section))
    elseif r.CF_GetCommandText then
      text = r.CF_GetCommandText(section, cmd)
    end
    if not text or text == "" then text = "Action " .. m.id end
  else
    text = "Missing action " .. m.id
  end
  if m.type == "midi" then text = "[MIDI editor] " .. text end
  name_cache[cache_key] = text
  return text
end

local function run_map(m)
  if m.type == "func" then
    local f = FUNCS[m.id]
    if f and f.run then f.run(m.arg or 1) end
    return
  end
  local cmd = command_id(m)
  if cmd == 0 then
    say("That action no longer exists: " .. m.id)
  elseif m.type == "midi" then
    if not r.MIDIEditor_LastFocused_OnCommand(cmd, false) then say("No MIDI editor is open") end
  else
    r.Main_OnCommand(cmd, 0)
  end
end

local function is_on(m)
  if m.type == "func" then
    local f = FUNCS[m.id]
    return f and f.on and f.on(m.arg or 1) or false
  end
  local cmd = command_id(m)
  if cmd == 0 then return false end
  if m.type == "action" then
    local play = r.GetPlayState()
    if cmd == 1007 or cmd == 40044 or cmd == 40073 then return play & 1 == 1 end
    if cmd == 1008 then return play & 2 == 2 end
    if cmd == 1013 then return play & 4 == 4 end
  end
  return r.GetToggleCommandStateEx(m.type == "midi" and MIDI_SECTION or MAIN_SECTION, cmd) == 1
end

------------------------------------------------------------------------------
-- Mapping file
------------------------------------------------------------------------------

local DATA_DIR = r.GetResourcePath() .. "/Data/" .. TITLE
local MAP_FILE = DATA_DIR .. "/mapping.txt"

local function default_maps()
  local m = {}
  local function act(key, id, rep) m[key] = {type = "action", id = tostring(id), rep = rep} end
  local function fn(key, id, arg, rep) m[key] = {type = "func", id = id, arg = arg, rep = rep} end
  act("N:n82", 1007)          -- Play
  act("N:n81", 1016)          -- Stop
  act("N:n73", 1013)          -- Record
  fn("N:n83", "play_start")
  act("N:n80", 9)             -- Toggle record arm for selected tracks
  act("N:n71", 41043, true)   -- Back one measure
  act("N:n72", 41042, true)   -- Forward one measure
  act("S:n71", 40172)         -- Previous marker
  act("S:n72", 40173)         -- Next marker
  act("N:n68", 40646, true)   -- Cursor left by grid
  act("N:n69", 40647, true)   -- Cursor right by grid
  act("N:n70", 40157)         -- Insert marker
  act("S:n70", 40434)         -- Edit cursor to play cursor
  act("N:n67", 40029)         -- Undo
  act("S:n67", 40030)         -- Redo
  act("N:n122", 40057)        -- Copy
  act("S:n122", 41295)        -- Duplicate items
  act("N:n9", 40697)          -- Remove items/tracks/points
  act("N:n12", 40316)         -- Quantize item positions
  act("N:n15", 1157)          -- Toggle snapping
  act("N:n11", 1068)          -- Toggle repeat
  act("N:n53", 1134)          -- Tap tempo
  act("S:n53", 40364)         -- Metronome
  act("N:n52", 40078)         -- Mixer
  act("N:n50", 50124)         -- Media explorer
  act("S:n50", 40271)         -- FX browser
  act("N:n114", 40605)        -- Action list
  act("N:n13", 40296)         -- Select all tracks
  act("N:n14", 40291)         -- FX chain of current track
  fn("N:n75", "auto_cycle")
  act("N:n66", 40295)         -- Zoom out project
  act("S:n66", 40031)         -- Zoom time selection
  act("N:n54", 1012, true)    -- Zoom in
  act("N:n55", 1011, true)    -- Zoom out
  fn("S:n54", "vol_up", nil, true)
  fn("S:n55", "vol_down", nil, true)
  act("N:n79", 8)             -- Toggle FX bypass for selected tracks
  act("N:n39", 40339)         -- Unmute all
  act("N:n40", 40340)         -- Unsolo all
  act("N:n4", 6)              -- Toggle mute for selected tracks
  act("S:n4", 7)              -- Toggle solo for selected tracks
  act("N:n42", 40717)         -- Select items in time selection
  act("N:n33", 40625)         -- Time selection start
  act("N:n34", 40626)         -- Time selection end
  act("S:n33", 40222)         -- Loop start
  act("S:n34", 40223)         -- Loop end
  fn("N:n0", "strip_next")
  fn("N:strip", "s_volume")
  fn("S:strip", "s_pan")
  act("N:jogL", 40646)
  act("N:jogR", 40647)
  act("S:jogL", 40286)        -- Previous track
  act("S:jogR", 40285)        -- Next track
  act("N:n111", 40044)        -- Play/stop
  for i, note in ipairs({35, 36, 37, 38}) do
    fn("N:n" .. note, "bank_" .. BANKS[i])
    fn("S:n" .. note, "bank_" .. BANKS[i + 4])
  end
  for i = 1, 16 do
    fn("N:A:p" .. i, "track_select", i)
    fn("N:B:p" .. i, "track_mute", i)
    fn("N:C:p" .. i, "track_solo", i)
    fn("N:D:p" .. i, "track_arm", i)
    fn("N:E:p" .. i, "goto_marker", i)
  end
  return m
end

local function ensure_extra(key)
  local id = key:match("(n%d+)$")
  if id and not by_id[id] then add_control(id, "Note " .. id:sub(2)) end
end

local function write_file(path)
  local lines = {"# " .. TITLE .. " mapping, version 1"}
  local function sorted(t)
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys)
    return ipairs(keys)
  end
  for _, k in sorted(cfg) do lines[#lines + 1] = "set\t" .. k .. "\t" .. cfg[k] end
  for _, k in sorted(maps) do
    local m = maps[k]
    lines[#lines + 1] = table.concat({"map", k, m.type, m.id, m.arg or "",
      m.rep and "1" or "", m.color and table.concat(m.color, ",") or ""}, "\t")
  end
  local f, err = io.open(path, "wb")
  if not f then return false, err end
  local ok, werr = f:write(table.concat(lines, "\n"), "\n")
  f:close()
  return ok ~= nil, werr
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return end
  local text = f:read("a")
  f:close()
  if not text:find("^# " .. TITLE) then return nil, "not a mapping file" end
  local new_maps, new_cfg = {}, {}
  for line in text:gmatch("[^\r\n]+") do
    local f_ = {}
    for field in (line .. "\t"):gmatch("(.-)\t") do f_[#f_ + 1] = field end
    if f_[1] == "set" and cfg[f_[2]] and f_[3] then
      new_cfg[f_[2]] = f_[3]
    elseif f_[1] == "map" and f_[4] and f_[4] ~= ""
      and (f_[3] == "action" or f_[3] == "midi" or f_[3] == "func") then
      local R, G, B = (f_[7] or ""):match("^(%d+),(%d+),(%d+)$")
      new_maps[f_[2]] = {type = f_[3], id = f_[4], arg = math.tointeger(tonumber(f_[5])),
        rep = f_[6] == "1" or nil,
        color = R and {clamp(R // 1, 0, 127), clamp(G // 1, 0, 127), clamp(B // 1, 0, 127)} or nil}
    end
  end
  return new_maps, new_cfg
end

function maps_changed()
  r.RecursiveCreateDirectory(DATA_DIR, 0)
  local ok, err = write_file(MAP_FILE)
  if not ok then say("Could not save the mapping: " .. tostring(err), 15) end
end

------------------------------------------------------------------------------
-- MIDI devices
------------------------------------------------------------------------------

local function device_list(count, get)
  local list = {}
  for i = 0, count - 1 do
    local ok, name = get(i, "")
    if ok then list[#list + 1] = {idx = i, name = name} end
  end
  return list
end
local function inputs() return device_list(r.GetNumMIDIInputs(), r.GetMIDIInputName) end
local function outputs() return device_list(r.GetNumMIDIOutputs(), r.GetMIDIOutputName) end

local function find_device(list, wanted)
  if wanted ~= "" then
    for _, d in ipairs(list) do if d.name == wanted then return d.idx end end
    return
  end
  local best, best_score = nil, 0
  for _, d in ipairs(list) do
    local n = d.name:lower()
    local score = 0
    if n:find("mpc", 1, true) then
      score = 1 + (n:find("studio", 1, true) and 1 or 0) + (n:find("public", 1, true) and 4 or 0)
      if n:find("private", 1, true) then score = 0 end
    end
    if score > best_score then best, best_score = d.idx, score end
  end
  return best
end

local sent_cc, sent_pad = {}, {}

local function resolve_devices()
  in_dev = find_device(inputs(), cfg.in_name)
  local out = find_device(outputs(), cfg.out_name)
  if out ~= out_dev then
    out_dev = out
    sent_cc, sent_pad = {}, {} -- new or reconnected: light everything again
  end
end

------------------------------------------------------------------------------
-- Lights
------------------------------------------------------------------------------

local function send_cc(cc, value)
  r.StuffMIDIMessage(16 + out_dev, 0xB0, cc, value)
end

local function send_pad(pad, R, G, B)
  if r.SendMIDIMessageToHardware then
    r.SendMIDIMessageToHardware(out_dev,
      string.char(0xF0, 0x47, 0x47, 0x4A, 0x65, 0x00, 0x04, pad - 1, R, G, B, 0xF7))
  end
end

local function pad_rgb(m)
  if m.color then return m.color[1], m.color[2], m.color[3] end
  local f = m.type == "func" and FUNCS[m.id]
  if f and f.rgb then return f.rgb(m.arg or 1) end
  if m.type == "midi" then return 90, 0, 127 end
  return 0, 40, 127
end

local function exists(m)
  local f = m.type == "func" and FUNCS[m.id]
  return not (f and f.exists) or f.exists(m.arg or 1)
end

local function pad_light(i, shift)
  local id = "p" .. i
  local m = maps[key_for(id, shift)]
  if not m or not exists(m) then return 0, 0, 0 end
  local R, G, B = pad_rgb(m)
  if held[id] or is_on(m) then return R, G, B end
  local function dim(v) return v == 0 and 0 or math.max(1, v // 8) end
  return dim(R), dim(G), dim(B)
end

local function button_light(c, shift)
  local two = c.led == 2
  if c.note == NOTE_SHIFT and cfg.shift_mod == "1" then return shift and 4 or 2 end
  local m = maps[key_for(c.id, shift)]
  if not m or not exists(m) then return 0 end
  if held[c.id] then return two and 4 or 2 end
  if is_on(m) then return two and 3 or 2 end
  return two and 2 or 1
end

-- Only changes are sent, a few at a time, so the controller is never flooded.
local function update_lights()
  if not out_dev then return end
  local shift = hw_shift
  local budget = 10
  local function cc(num, value)
    if sent_cc[num] ~= value and budget > 0 then
      send_cc(num, value)
      sent_cc[num], budget = value, budget - 1
    end
  end
  for _, c in ipairs(controls) do
    if c.led then cc(c.note, button_light(c, shift)) end
  end
  local m = maps[key_for("strip", shift)]
  local f = m and FUNCS[m.id]
  local v = f and f.slider and f.slider.get(m.arg or 1) or 0
  for i, num in ipairs(STRIP_LEDS) do
    cc(num, math.floor(clamp(v * #STRIP_LEDS - (i - 1), 0, 1) * 127))
  end
  budget = 4
  for i = 1, 16 do
    local R, G, B = pad_light(i, shift)
    local rgb = R << 16 | G << 8 | B
    if sent_pad[i] ~= rgb and budget > 0 then
      send_pad(i, R, G, B)
      sent_pad[i], budget = rgb, budget - 1
    end
  end
end

local function lights_off()
  if not out_dev then return end
  for _, c in ipairs(controls) do if c.led then send_cc(c.note, 0) end end
  for _, num in ipairs(STRIP_LEDS) do send_cc(num, 0) end
  for i = 1, 16 do send_pad(i, 0, 0, 0) end
  sent_cc, sent_pad = {}, {}
end

------------------------------------------------------------------------------
-- Input from the controller
------------------------------------------------------------------------------

local function editing() return visible and edit_mode or prompt ~= nil end

local function press(id)
  flash[id] = r.time_precise() + 0.15
  if id == "n" .. NOTE_SHIFT and cfg.shift_mod == "1" then
    hw_shift = true
    if visible then view_shift = not edit_mode or not view_shift end
    return
  end
  if editing() then
    if not prompt then selected = id end
    return
  end
  local m = maps[key_for(id, hw_shift)]
  -- Remember what was pressed even if it is unassigned, so its release is ignored
  held[id] = {map = m, next = r.time_precise() + 0.4}
  if m then run_map(m) end
end

local function release(id)
  held[id] = nil
  if id == "n" .. NOTE_SHIFT and cfg.shift_mod == "1" then
    hw_shift = false
    if visible and not edit_mode then view_shift = false end
  end
end

local function turn(id, steps)
  flash[id] = r.time_precise() + 0.15
  if editing() then
    if not prompt then selected = id end
    return
  end
  local m = maps[key_for(id, hw_shift)]
  if m then for _ = 1, math.min(steps, 8) do run_map(m) end end
end

local strip_active -- slider being moved, so the release can finish the same one
local function apply_strip(done)
  if strip_value and not editing() then
    local m = maps[key_for("strip", hw_shift)]
    local f = m and FUNCS[m.id]
    if f and f.slider then
      strip_active = {f = f.slider, value = strip_value / 127, arg = m.arg or 1}
      f.slider.set(strip_active.value, false, strip_active.arg)
    end
  end
  strip_value = nil
  if done and strip_active then
    strip_active.f.set(strip_active.value, true, strip_active.arg)
    strip_active = nil
  end
end

local function on_midi(b1, b2, b3)
  local kind, ch = b1 & 0xF0, (b1 & 0x0F) + 1
  if kind == 0x90 or kind == 0x80 then
    local down = kind == 0x90 and b3 > 0
    local id
    if ch == 10 and PAD_BY_NOTE[b2] then
      id = "p" .. PAD_BY_NOTE[b2]
    elseif ch == 1 then
      id = "n" .. b2
      ensure_extra(id)
    else
      return
    end
    if b2 == NOTE_TOUCH and ch == 1 and not down then apply_strip(true) end
    if down then press(id) else release(id) end
  elseif kind == 0xB0 and ch == 1 then
    if b2 == CC_JOG and b3 ~= 0 then
      if b3 < 64 then turn("jogR", b3) else turn("jogL", 128 - b3) end
    elseif b2 == CC_STRIP then
      flash.strip = r.time_precise() + 0.15
      if editing() then
        if not prompt then selected = "strip" end
      else
        strip_value = b3
      end
    end
  end
end

local function skip_pending_midi()
  last_seq = r.MIDI_GetRecentInputEvent(0)
end

local function read_midi()
  local events = {}
  local newest, i = last_seq, 0
  while i < 1000 do
    local seq, buf, _, dev = r.MIDI_GetRecentInputEvent(i)
    if seq == 0 or seq == last_seq then break end
    if i == 0 then newest = seq end
    events[#events + 1] = {buf, dev & 0xFFFF}
    i = i + 1
  end
  last_seq = newest
  for n = #events, 1, -1 do
    local buf, dev = events[n][1], events[n][2]
    if #buf >= 3 then
      local b1, b2, b3 = buf:byte(1, 3)
      if detecting and b1 & 0xE0 == 0x80 then
        local _, name = r.GetMIDIInputName(dev, "")
        cfg.in_name, detecting = name, false
        -- Windows calls a second port "MIDIIN2 (...)" and its output "MIDIOUT2 (...)"
        local out_name = name:gsub("^MIDIIN", "MIDIOUT")
        for _, d in ipairs(outputs()) do
          if d.name == out_name then cfg.out_name = out_name end
        end
        resolve_devices()
        maps_changed()
        say("Using input: " .. name)
      end
      if dev == in_dev then
        got_midi = true
        -- Pad pressure would hide the more useful messages
        if b1 & 0xF0 ~= 0xA0 and b1 & 0xF0 ~= 0xD0 then
          monitor = ("Last MIDI: %02X %02X %02X"):format(b1, b2, b3)
        end
        on_midi(b1, b2, b3)
      end
    end
  end
  apply_strip(false)
end

local function run_repeats()
  local now = r.time_precise()
  for _, h in pairs(held) do
    if h.map and h.map.rep and now >= h.next then
      h.next = now + 0.1
      run_map(h.map)
    end
  end
end

------------------------------------------------------------------------------
-- Assigning
------------------------------------------------------------------------------

local function assign(key, m)
  local old = maps[key]
  if m and old then m.color = m.color or old.color end
  maps[key] = m
  maps_changed()
end

local function open_action_picker(section)
  if not r.PromptForAction then
    r.MB("This REAPER version is too old to pick actions from a script. Please update REAPER.", TITLE, 0)
    return
  end
  if prompt then r.PromptForAction(-1, 0, prompt.section) end
  local key = key_for(selected, view_shift)
  local m = maps[key]
  local same = m and (m.type == "midi") == (section == MIDI_SECTION) and m.type ~= "func"
  r.PromptForAction(1, same and command_id(m) or 0, section)
  prompt = {key = key, section = section, name = by_id[selected].name}
end

local function poll_action_picker()
  if not prompt then return end
  local cmd = r.PromptForAction(0, 0, prompt.section)
  if cmd == 0 then return end
  if cmd > 0 then
    local kind = prompt.section == MIDI_SECTION and "midi" or "action"
    assign(prompt.key, {type = kind, id = stable_id(cmd)})
    say(prompt.name .. " now runs: " .. map_name(maps[prompt.key]))
    r.PromptForAction(-1, 0, prompt.section)
  end
  prompt = nil
  skip_pending_midi()
end

-- Menus stop the script while open, so anything pressed meanwhile is dropped.
local function show_menu(x, y, str)
  gfx.x, gfx.y = x, y
  local choice = gfx.showmenu(str)
  held, hw_shift = {}, false
  skip_pending_midi()
  return choice
end

local function pick_function(x, y)
  local groups = selected == "strip" and SLIDER_MENU or FUNC_MENU
  local items, ids = {}, {}
  for _, g in ipairs(groups) do
    if g[1] then items[#items + 1] = ">" .. g[1] end
    for i, id in ipairs(g[2]) do
      ids[#ids + 1] = id
      local f = FUNCS[id]
      local last = g[1] and i == #g[2]
      items[#items + 1] = (last and "<" or "") .. f.name .. (f.arg and "..." or "")
    end
  end
  local id = ids[show_menu(x, y, table.concat(items, "|"))]
  if not id then return end
  local arg
  if FUNCS[id].arg then
    local default = by_id[selected].pad or 1
    local ok, text = r.GetUserInputs(FUNCS[id].name, 1, FUNCS[id].arg, tostring(default))
    arg = ok and math.tointeger(tonumber(text))
    skip_pending_midi()
    if not ok then return end
    if not arg or arg < 1 then return say("Please enter a whole number from 1 up") end
  end
  assign(key_for(selected, view_shift), {type = "func", id = id, arg = arg})
end

local function pick_color()
  local m = maps[key_for(selected, view_shift)]
  if not m then return say("Assign something to this pad first") end
  local ok, native = r.GR_SelectColor(r.GetMainHwnd())
  skip_pending_midi()
  if ok == 0 then return end
  local R, G, B = r.ColorFromNative(native)
  m.color = {R // 2, G // 2, B // 2}
  maps_changed()
end

------------------------------------------------------------------------------
-- Start with REAPER (__startup.lua)
------------------------------------------------------------------------------

local STARTUP_FILE = r.GetResourcePath() .. "/Scripts/__startup.lua"
local S_BEGIN, S_END = "-- BEGIN " .. TITLE, "-- END " .. TITLE
local _, _, _, own_cmd = r.get_action_context()

local function read_startup()
  local f = io.open(STARTUP_FILE, "rb")
  if not f then return "" end
  local text = f:read("a")
  f:close()
  return text
end

local function starts_with_reaper()
  return read_startup():find(S_BEGIN, 1, true) ~= nil
end

local function toggle_startup()
  local text = read_startup()
  local a = text:find(S_BEGIN, 1, true)
  local new
  if a then
    local _, b = text:find(S_END, a, true)
    if not b then return say("Please remove the script's lines from __startup.lua by hand") end
    if text:sub(b + 1, b + 1) == "\n" then b = b + 1 end
    new = text:sub(1, a - 1) .. text:sub(b + 1)
  else
    local name = own_cmd and own_cmd > 0 and r.ReverseNamedCommandLookup(own_cmd)
    if not name or name == "" then return say("Run this script from the action list first") end
    if text ~= "" and text:sub(-1) ~= "\n" then text = text .. "\n" end
    new = text .. table.concat({S_BEGIN,
      "do",
      "  local cmd = reaper.NamedCommandLookup(\"_" .. name .. "\")",
      "  if cmd ~= 0 then",
      "    reaper.SetExtState(\"" .. EXT .. "\", \"start_hidden\", \"1\", false)",
      "    reaper.Main_OnCommand(cmd, 0)",
      "  end",
      "end",
      S_END}, "\n") .. "\n"
  end
  local f, err = io.open(STARTUP_FILE, "wb")
  if not f then return say("Could not write __startup.lua: " .. tostring(err)) end
  f:write(new)
  f:close()
  say(a and "The script no longer starts with REAPER" or "The script now starts with REAPER, without its window")
end

------------------------------------------------------------------------------
-- Settings menu
------------------------------------------------------------------------------

local function export_mapping()
  local ok, path
  if r.GetUserFileName then
    ok, path = r.GetUserFileName(0, "Export mapping", "mpc-studio-2-mapping.txt", "Text files|*.txt")
  else
    ok, path = r.GetUserInputs("Export mapping", 1, "File path,extrawidth=300",
      r.GetResourcePath() .. "/mpc-studio-2-mapping.txt")
  end
  if not ok or not path or path == "" then return end
  local done, err = write_file(path)
  say(done and "Exported to " .. path or "Export failed: " .. tostring(err))
end

local function import_mapping()
  local ok, path = r.GetUserFileNameForRead("", "Import mapping", "txt")
  if not ok then return end
  local new_maps, err = read_file(path)
  if not new_maps then return say("Import failed: " .. (err or "could not open the file")) end
  -- Keep this computer's MIDI device choice
  maps = new_maps
  for key in pairs(maps) do ensure_extra(key) end
  maps_changed()
  say("Imported " .. path)
end

local function settings_menu(x, y)
  local items, handlers = {}, {}
  local function add(text, fn) items[#items + 1] = text; handlers[#handlers + 1] = fn end
  local function clean(s) return (s:gsub("[|<>#!]", " ")) end
  local function devices(label, list, field)
    items[#items + 1] = ">" .. label
    add((cfg[field] == "" and "!" or "") .. "Find automatically", function()
      cfg[field] = ""
    end)
    if #list == 0 then items[#items] = "<" .. items[#items] end
    for i, d in ipairs(list) do
      add((i == #list and "<" or "") .. (cfg[field] == d.name and "!" or "") .. clean(d.name),
        function() cfg[field] = d.name end)
    end
  end
  add("Detect input: press a button on the MPC", function() detecting = true end)
  devices("MIDI input", inputs(), "in_name")
  devices("MIDI output (lights)", outputs(), "out_name")
  items[#items + 1] = ""
  add((cfg.shift_mod == "1" and "!" or "") .. "Use the Shift button for a second layer", function()
    cfg.shift_mod = cfg.shift_mod == "1" and "0" or "1"
    view_shift = false
  end)
  add((starts_with_reaper() and "!" or "") .. "Start with REAPER", toggle_startup)
  items[#items + 1] = ""
  add("Export mapping...", export_mapping)
  add("Import mapping...", import_mapping)
  add("Restore the default mapping...", function()
    if r.MB("Replace your whole mapping with the defaults?", TITLE, 4) == 6 then maps = default_maps() end
  end)
  add("Clear the whole mapping...", function()
    if r.MB("Remove every assignment?", TITLE, 4) == 6 then maps = {} end
  end)
  items[#items + 1] = ""
  add("Stop the script", function() quitting = true end)
  local fn = handlers[show_menu(x, y, table.concat(items, "|"))]
  if not fn then return end
  fn()
  skip_pending_midi()
  resolve_devices()
  maps_changed()
end

------------------------------------------------------------------------------
-- Window
------------------------------------------------------------------------------

local W, H = 1240, 700
local scale, mouse_was_down, clicked = 1, false, false

local function rgb(hex) gfx.set((hex >> 16 & 255) / 255, (hex >> 8 & 255) / 255, (hex & 255) / 255, 1) end
local function px(v) return math.floor(v * scale + 0.5) end
local function box(x, y, w, h, hex, filled)
  rgb(hex)
  gfx.rect(px(x), px(y), px(w), px(h), filled and 1 or 0)
end
local function font(size, bold) gfx.setfont(1, "Arial", px(size), bold and string.byte("b") or 0) end

-- Draws text cut to fit w, optionally over two lines
local function text(str, x, y, w, hex, lines)
  rgb(hex)
  local max, line_h = px(w), gfx.texth
  local function fits(s) return gfx.measurestr(s) <= max end
  for n = 1, lines or 1 do
    if str == "" then return end
    local part = str
    if not fits(part) then
      local lo = #str
      while lo > 1 and not fits(str:sub(1, lo) .. (n == (lines or 1) and ".." or "")) do lo = lo - 1 end
      if n < (lines or 1) then
        local space = str:sub(1, lo + 1):match("^.*()%s")
        if space and space > 1 then lo = space - 1 end
        part = str:sub(1, lo)
      else
        part = str:sub(1, lo) .. ".."
      end
      str = str:sub(lo + 1):gsub("^%s+", "")
    else
      str = ""
    end
    gfx.x, gfx.y = px(x), px(y) + (n - 1) * line_h
    gfx.drawstr(part)
  end
end

local function over(x, y, w, h)
  return gfx.mouse_x >= px(x) and gfx.mouse_x < px(x + w)
    and gfx.mouse_y >= px(y) and gfx.mouse_y < px(y + h)
end

local function ui_button(label, x, y, w, h, active, disabled)
  local hot = over(x, y, w, h) and not disabled
  box(x, y, w, h, active and 0xB8322A or hot and 0x4A4F57 or 0x34383E, true)
  font(14)
  local tw = gfx.measurestr(label)
  rgb(disabled and 0x6A6F76 or 0xF0F0F0)
  gfx.x, gfx.y = px(x) + (px(w) - tw) // 2, px(y) + (px(h) - gfx.texth) // 2
  gfx.drawstr(label)
  return hot and clicked
end

local function draw_cell(id, x, y, w, h)
  local c = by_id[id]
  local m = maps[key_for(id, view_shift)]
  local lit = held[id] or (flash[id] or 0) > r.time_precise()
  local shift_key = id == "n" .. NOTE_SHIFT and cfg.shift_mod == "1"
  box(x, y, w, h, lit and 0x59606A or over(x, y, w, h) and 0x33373D or 0x26292E, true)
  if c.pad and m then
    local R, G, B = pad_rgb(m)
    gfx.set(R / 127, G / 127, B / 127, exists(m) and 1 or 0.3)
    gfx.rect(px(x), px(y), px(w), px(5), 1)
  end
  if id == selected then
    box(x, y, w, h, 0xFFB23E)
    box(x + 1, y + 1, w - 2, h - 2, 0xFFB23E)
  end
  font(13, true)
  text(c.name, x + 7, y + 8, w - 12, 0xFFFFFF)
  font(12)
  local label = shift_key and "Second layer" or m and map_name(m) or "-"
  text(label, x + 7, y + 25, w - 12, m and 0xB9C2CC or 0x767C84, c.pad and 3 or 2)
  if over(x, y, w, h) and clicked then selected = id end
end

local function draw_details(y)
  box(16, y, W - 32, 122, 0x1F2226, true)
  local c = by_id[selected]
  local key = key_for(selected, view_shift)
  local m = maps[key]
  local where = c.name .. (c.pad and ", bank " .. BANKS[bank] or "") .. (view_shift and ", with Shift" or "")
  font(18, true)
  text(where, 30, y + 12, 400, 0xFFFFFF)
  font(16)
  local shift_key = c.note == NOTE_SHIFT and cfg.shift_mod == "1"
  text(shift_key and "Hold for the second layer. You can free this button under Settings."
    or m and map_name(m) or "Nothing assigned", 30, y + 38, W - 80, 0xFFB23E)
  local by = y + 74
  if shift_key then return end
  local strip = selected == "strip"
  if ui_button("REAPER action...", 30, by, 150, 32, false, strip) then open_action_picker(MAIN_SECTION) end
  if ui_button("MIDI editor action...", 188, by, 170, 32, false, strip) then open_action_picker(MIDI_SECTION) end
  if ui_button("Built-in function...", 366, by, 160, 32) then pick_function(px(366), px(by + 32)) end
  local turns = selected == "jogL" or selected == "jogR"
  if ui_button("Repeat while held: " .. (m and m.rep and "on" or "off"), 534, by, 180, 32, false,
      not m or strip or turns) then
    m.rep = not m.rep or nil
    maps_changed()
  end
  if ui_button("Pad colour...", 722, by, 120, 32, false, not c.pad or not m) then pick_color() end
  if ui_button("Run now", 850, by, 100, 32, false, not m or strip) then run_map(m) end
  if ui_button("Clear", 958, by, 90, 32, false, not m) then assign(key, nil) end
end

local function draw()
  scale = math.max(0.4, math.min(gfx.w / W, gfx.h / H))
  local down = gfx.mouse_cap & 1 == 1
  clicked = down and not mouse_was_down
  mouse_was_down = down
  rgb(0x17191C)
  gfx.rect(0, 0, gfx.w, gfx.h, 1)

  -- Header
  if ui_button("EDIT", 16, 12, 80, 30, edit_mode) then edit_mode, held = true, {} end
  if ui_button("LIVE", 96, 12, 80, 30, not edit_mode) then edit_mode, view_shift = false, false end
  font(14)
  text(edit_mode and "Touch a control on the MPC to select it" or "The MPC runs your assignments",
    190, 18, 330, 0xB9C2CC)
  if ui_button("Normal", 540, 12, 90, 30, not view_shift) then view_shift = false end
  if ui_button("With Shift", 630, 12, 100, 30, view_shift, cfg.shift_mod ~= "1") then view_shift = true end
  if ui_button("Hide window", 1010, 12, 110, 30) then visible = false end
  if ui_button("Settings", 1130, 12, 94, 30) then settings_menu(px(1130), px(42)) end

  -- Pads, with pad 1 at the bottom left like the hardware
  for i, name in ipairs(BANKS) do
    if ui_button("Bank " .. name, 16 + (i - 1) * 62, 54, 58, 26, bank == i) then bank = i end
  end
  for i = 1, 16 do
    local col, row = (i - 1) % 4, 3 - (i - 1) // 4
    draw_cell("p" .. i, 16 + col * 124, 90 + row * 107, 118, 101)
  end

  -- Everything else
  local rows = math.max(8, math.ceil(#controls / 6))
  local cell_h = 462 / rows
  for i, c in ipairs(controls) do
    local col, row = (i - 1) % 6, (i - 1) // 6
    draw_cell(c.id, 528 + col * 117, 54 + row * cell_h, 111, cell_h - 5)
  end

  draw_details(528)

  -- Status line
  font(13)
  local dev, problem
  if not in_dev then
    dev, problem = "MPC Studio not found. Connect it, or choose the port under Settings.", true
  else
    local _, name = r.GetMIDIInputName(in_dev, "")
    dev = "Input: " .. name
    if out_dev then
      local _, out_name = r.GetMIDIOutputName(out_dev, "")
      dev = dev .. "   Lights: " .. out_name
    else
      dev, problem = dev .. "   No output for the lights, choose one under Settings", true
    end
    dev = dev .. "   " .. (got_midi and monitor
      or "Nothing received yet. Is the input enabled in Preferences > MIDI Inputs?")
  end
  local now = r.time_precise()
  if detecting then
    dev, problem = "Press any button on the MPC now...", true
  elseif prompt then
    dev, problem = "Choose an action for " .. prompt.name .. " in the action list window", true
  elseif now < status_until then
    dev, problem = status, false
  end
  text(dev, 18, 666, W - 36, problem and 0xFFB23E or 0x9AA3AD)
  gfx.update()
end

local function open_window()
  gfx.ext_retina = 1
  local w = tonumber(r.GetExtState(EXT, "w")) or W
  local h = tonumber(r.GetExtState(EXT, "h")) or H
  local x = tonumber(r.GetExtState(EXT, "x")) or 80
  local y = tonumber(r.GetExtState(EXT, "y")) or 80
  gfx.init(TITLE, w, h, tonumber(r.GetExtState(EXT, "dock")) or 0, x, y)
  visible, edit_mode = true, true
end

local function close_window()
  local dock, x, y, w, h = gfx.dock(-1, 0, 0, 0, 0)
  if w and w > 100 and h > 100 then
    for k, v in pairs({dock = dock, x = x, y = y, w = w, h = h}) do
      r.SetExtState(EXT, k, tostring(math.floor(v)), true)
    end
  end
  if prompt then
    r.PromptForAction(-1, 0, prompt.section)
    prompt = nil
  end
  gfx.quit()
  visible, view_shift, detecting = false, false, false
end

------------------------------------------------------------------------------
-- Main loop
------------------------------------------------------------------------------

local cycle, window_open = 0, false

local function replaced() return r.GetExtState(EXT, "token") ~= token end

local function loop()
  -- A newer copy of the script took over
  if replaced() or quitting then return end
  cycle = cycle + 1
  if cycle % 60 == 0 then resolve_devices() end
  if cycle % 300 == 0 then name_cache = {} end
  read_midi()
  run_repeats()
  poll_action_picker()
  if cycle % 2 == 0 then update_lights() end
  if window_open then
    if gfx.getchar() < 0 then
      visible = false
    else
      draw()
    end
    if not visible then
      close_window()
      window_open = false
    end
  end
  r.defer(loop)
end

local function on_exit()
  if window_open then close_window() end
  if not replaced() then lights_off() end
  if r.set_action_options then r.set_action_options(8) end
end

local function start()
  -- Running the script again restarts it, which brings the window back
  if r.set_action_options then r.set_action_options(1 | 2 | 4) end
  token = tostring(r.time_precise())
  r.SetExtState(EXT, "token", token, false)
  local loaded, loaded_cfg = read_file(MAP_FILE)
  if loaded then
    maps = loaded
    for k, v in pairs(loaded_cfg) do cfg[k] = v end
    for key in pairs(maps) do ensure_extra(key) end
  else
    maps = default_maps()
    if r.file_exists(MAP_FILE) then
      say("The mapping file could not be read, so the defaults are loaded", 15)
    else
      maps_changed()
    end
  end
  resolve_devices()
  skip_pending_midi()
  if r.GetExtState(EXT, "start_hidden") == "1" then
    r.DeleteExtState(EXT, "start_hidden", false)
  else
    open_window()
    window_open = true
  end
  r.atexit(on_exit)
  loop()
end

start()
