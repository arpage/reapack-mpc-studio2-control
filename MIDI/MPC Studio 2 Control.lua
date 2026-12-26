-- @description MPC Studio 2 Control
-- @author arpage
-- @version 1.5.0
-- @changelog
--   Lay out the window like the MPC Studio's front panel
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
--   Under Settings > MPC screen you can change the text and picture on the MPC.
--
--   In EDIT mode, touch a control on the MPC to select it, then pick an action.
--   In LIVE mode, the controls run what you assigned.

local r = reaper
local TITLE = "MPC Studio 2 Control"
local VERSION = "1.5.0"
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
local CONTROLS = {
  {"n0", "Touch Strip", 2}, {"strip", "Strip"}, {"n78", "Touch"},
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
for _, g in ipairs(CONTROLS) do add_control(g[1], g[2], g[3]) end
for i = 1, 16 do by_id["p" .. i] = {id = "p" .. i, name = "Pad " .. i, pad = i} end

------------------------------------------------------------------------------
-- State
------------------------------------------------------------------------------

local maps = {}          -- key -> {type=, id=, arg=, rep=, color=}
local DEFAULT_LINES = {"{icon} {position}", "{track}", "{bank}  {tempo}", "{last}"}
local cfg = {in_name = "", out_name = "", shift_mod = "1",
  screen = "1"}
for i, line in ipairs(DEFAULT_LINES) do cfg["line" .. i] = line end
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
local cycle = 0
local function cycle_is(n) return cycle % n == 0 end

local function say(text, secs)
  status, status_until = text, r.time_precise() + (secs or 6)
end

-- What the {last} field on the MPC screen shows
local last_text = ""
local function notify(text)
  say(text)
  last_text = text
end

-- 60 -> "60 / 3C / C4". Middle C is C4, as in REAPER.
local NOTE_NAMES = {[0] = "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"}
local function note_text(n)
  return ("%d / %02X / %s%d"):format(n, n, NOTE_NAMES[n % 12], n // 12 - 1)
end

local function note_name(n) return NOTE_NAMES[n % 12] .. n // 12 - 1 end

-- Accepts "36" or a name such as "C2", "f#3" or "Bb1"
local function parse_note(str)
  str = str:gsub("%s", "")
  local n = math.tointeger(tonumber(str))
  if not n then
    local letter, sign, octave = str:match("^(%a)([#b]?)(%-?%d+)$")
    local step = letter and ({C = 0, D = 2, E = 4, F = 5, G = 7, A = 9, B = 11})[letter:upper()]
    if not step then return end
    n = step + (sign == "#" and 1 or sign == "b" and -1 or 0) + (math.tointeger(tonumber(octave)) + 1) * 12
  end
  return n >= 0 and n <= 127 and n or nil
end

local function describe_midi(b1, b2, b3)
  local kind, ch = b1 & 0xF0, (b1 & 0x0F) + 1
  if kind == 0x90 then
    return ("Last MIDI: note %s, velocity %d, channel %d"):format(note_text(b2), b3, ch)
  elseif kind == 0xB0 then
    return ("Last MIDI: CC %d / %02X, value %d, channel %d"):format(b2, b2, b3, ch)
  end
  return ("Last MIDI: %02X %02X %02X"):format(b1, b2, b3)
end

-- What a control sends, for the details panel
local function control_midi(c)
  if c.pad then return "Note " .. note_text(PAD_NOTES[c.pad]) .. ", channel 10" end
  if c.note then return "Note " .. note_text(c.note) .. ", channel 1" end
  local cc = c.id == "strip" and CC_STRIP or CC_JOG
  return ("CC %d / %02X, channel 1"):format(cc, cc)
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

-- Overdub: record with the armed MIDI tracks in "MIDI overdub" mode, then put
-- their own record modes back once recording ends.
local overdub

local function end_overdub()
  for _, t in ipairs(overdub.tracks) do
    if r.ValidatePtr2(overdub.proj, t.track, "MediaTrack*") then
      r.SetMediaTrackInfo_Value(t.track, "I_RECMODE", t.mode)
    end
  end
  overdub = nil
end

local function check_overdub()
  if not overdub then return end
  if r.GetPlayState() & 4 == 4 then
    overdub.started = true
  elseif overdub.started or r.time_precise() > overdub.give_up then
    end_overdub()
  end
end

local function toggle_overdub()
  if r.GetPlayState() & 4 == 0 then
    if overdub then end_overdub() end
    local tracks, armed = {}, false
    for i = 0, r.CountTracks(0) - 1 do
      local t = r.GetTrack(0, i)
      if r.GetMediaTrackInfo_Value(t, "I_RECARM") > 0 then
        armed = true
        local input = math.floor(r.GetMediaTrackInfo_Value(t, "I_RECINPUT"))
        if input >= 0 and input & 4096 ~= 0 then
          tracks[#tracks + 1] = {track = t, mode = r.GetMediaTrackInfo_Value(t, "I_RECMODE")}
        end
      end
    end
    if not armed then return notify("Overdub: arm a track first") end
    for _, t in ipairs(tracks) do r.SetMediaTrackInfo_Value(t.track, "I_RECMODE", 7) end
    overdub = {proj = r.EnumProjects(-1), tracks = tracks, give_up = r.time_precise() + 10}
  end
  r.Main_OnCommand(1013, 0) -- Transport: Record, which also stops recording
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
  note = {name = "Play note", arg = "Note (36 or C2)", parse = parse_note,
    label = function(n) return "Play note " .. note_text(n) end,
    -- Pads and buttons hold the note, see press(). This short one is for the rest.
    run = function(n)
      r.StuffMIDIMessage(0, 0x90, n, 100)
      r.StuffMIDIMessage(0, 0x80, n, 0)
    end,
    rgb = function(n)
      if n % 12 == 0 then return 127, 45, 0 end          -- C
      if NOTE_NAMES[n % 12]:find("#") then return 70, 0, 127 end
      return 0, 110, 90
    end},
  play_start = {name = "Play from start of project",
    run = function() r.CSurf_GoStart(); r.OnPlayButton() end},
  overdub = {name = "Overdub onto existing MIDI", run = toggle_overdub,
    on = function() return overdub ~= nil and r.GetPlayState() & 4 == 4 end},
  auto_cycle = {name = "Cycle automation mode of selected tracks",
    run = function()
      local first = r.GetSelectedTrack2(0, 0, true)
      if not first then return end
      local mode = (r.GetTrackAutomationMode(first) + 1) % 5
      for i = 0, r.CountSelectedTracks2(0, true) - 1 do
        r.SetTrackAutomationMode(r.GetSelectedTrack2(0, i, true), mode)
      end
      notify("Automation mode: " .. AUTO_NAMES[mode])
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
  notify("Touch strip: " .. FUNCS[id].name)
end}
for i, name in ipairs(BANKS) do
  FUNCS["bank_" .. name] = {name = "Pad bank " .. name,
    run = function() bank = i end, on = function() return bank == i end}
end

local FUNC_MENU = {
  {"Tracks", {"track_select", "track_mute", "track_solo", "track_arm", "auto_cycle"}},
  {"Selected track", {"vol_up", "vol_down", "pan_left", "pan_right"}},
  {"FX parameter", {"fx_up", "fx_down"}},
  {"Navigation", {"goto_marker", "goto_region"}},
  {"MIDI", {"note"}},
  {"Transport", {"play_start", "overdub"}},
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
    if f and f.label then return f.label(m.arg or 1) end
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

-- Without the "Track: " style prefix, to fit the MPC screen
local function short_name(m)
  if m.type == "func" and m.id == "note" then return "Note " .. note_name(m.arg or 1) end
  local name = map_name(m)
  return m.type == "func" and name or name:match("^[%w %[%]]+: (.+)$") or name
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
  act("N:n83", 1008)          -- Pause
  fn("N:n80", "overdub")
  act("S:n80", 9)             -- Toggle record arm for selected tracks
  act("N:n71", 41043, true)   -- Back one measure
  act("N:n72", 41042, true)   -- Forward one measure
  act("S:n71", 40172)         -- Previous marker
  act("S:n72", 40173)         -- Next marker
  act("N:n68", 40646, true)   -- Cursor left by grid
  act("N:n69", 40647, true)   -- Cursor right by grid
  act("N:n70", 40157)         -- Insert marker
  act("S:n70", 40042)         -- Go to start of project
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
  local lines = {"# " .. TITLE .. " mapping, version 6"}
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
  -- Version 1 had no overdub function and used the button to arm tracks
  local old = new_maps["N:n80"]
  if text:find("^# " .. TITLE .. " mapping, version 1%s") and old and old.type == "action" and old.id == "9" then
    new_maps["S:n80"] = new_maps["S:n80"] or old
    new_maps["N:n80"] = {type = "func", id = "overdub"}
  end
  -- Version 5 filled pad bank F with the notes C2 to D#3
  if text:find("^# " .. TITLE .. " mapping, version 5%s") then
    for i = 1, 16 do
      local key = "N:F:p" .. i
      local m = new_maps[key]
      if m and m.type == "func" and m.id == "note" and m.arg == 35 + i then new_maps[key] = nil end
    end
  end
  -- Before version 4 Play Start played from the start of the project, and
  -- Shift + Locate moved the edit cursor to the play cursor
  if text:find("^# " .. TITLE .. " mapping, version [123]%s") then
    local play_start, locate = new_maps["N:n83"], new_maps["S:n70"]
    if play_start and play_start.type == "func" and play_start.id == "play_start" then
      new_maps["N:n83"] = {type = "action", id = "1008"}
    end
    if locate and locate.type == "action" and locate.id == "40434" then
      new_maps["S:n70"] = {type = "action", id = "40042"}
    end
  end
  -- Before version 3 the state was a word on its own line
  local c = new_cfg
  if text:find("^# " .. TITLE .. " mapping, version [12]%s")
    and c.line1 == "{state}" and c.line2 == "{position}" then
    c.line1, c.line2 = DEFAULT_LINES[1], ""
    if c.line3 == "{track}" and c.line4 == "{last}" then
      c.line2, c.line3 = DEFAULT_LINES[2], DEFAULT_LINES[3]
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
local frame -- the screen image being sent, or the last one sent
local test_until = 0 -- while testing, the screen and pads are all red

local function resolve_devices()
  in_dev = find_device(inputs(), cfg.in_name)
  local out = find_device(outputs(), cfg.out_name)
  if out ~= out_dev then
    out_dev = out
    sent_cc, sent_pad, frame = {}, {}, nil -- new or reconnected: light everything again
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
  if r.time_precise() < test_until then return 127, 0, 0 end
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
-- MPC screen: 160 x 80 pixels, sent as six PNG tiles in SysEx messages
------------------------------------------------------------------------------

local SCREEN_W, SCREEN_H = 160, 80
-- x, y, width, height, in the order the MPC software sends them
local TILES = {{0, 0, 60, 60}, {0, 60, 60, 20}, {60, 0, 60, 60}, {60, 60, 60, 20}, {120, 0, 40, 60}, {120, 60, 40, 20}}
local PICTURE_FILE = DATA_DIR .. "/screen.rgb"
local BLACK, WHITE = "\0\0\0", "\255\255\255"

-- font8x8 by Daniel Hepper (public domain), characters 32 to 126, 8 rows each,
-- lowest bit on the left
local FONT = table.concat({
  "0000000000000000183c3c1818001800363600000000000036367f367f3636000c3e031e301f0c00006333180c666300",
  "1c361c6e3b336e000606030000000000180c0606060c1800060c1818180c060000663cff3c660000000c0c3f0c0c0000",
  "00000000000c0c060000003f0000000000000000000c0c006030180c060301003e63737b6f673e000c0e0c0c0c0c3f00",
  "1e33301c06333f001e33301c30331e00383c36337f3078003f031f3030331e001c06031f33331e003f3330180c0c0c00",
  "1e33331e33331e001e33333e30180e00000c0c00000c0c00000c0c00000c0c06180c0603060c180000003f00003f0000",
  "060c1830180c06001e3330180c000c003e637b7b7b031e000c1e33333f3333003f66663e66663f003c66030303663c00",
  "1f36666666361f007f46161e16467f007f46161e16060f003c66030373667c003333333f333333001e0c0c0c0c0c1e00",
  "7830303033331e006766361e366667000f06060646667f0063777f7f6b63630063676f7b736363001c36636363361c00",
  "3f66663e06060f001e3333333b1e38003f66663e366667001e33070e38331e003f2d0c0c0c0c1e003333333333333f00",
  "33333333331e0c006363636b7f7763006363361c1c3663003333331e0c0c1e007f6331184c667f001e06060606061e00",
  "03060c18306040001e18181818181e00081c36630000000000000000000000ff0c0c18000000000000001e303e336e00",
  "0706063e66663b0000001e3303331e003830303e33336e0000001e333f031e001c36060f06060f0000006e33333e301f",
  "0706366e666667000c000e0c0c0c1e00300030303033331e070666361e3667000e0c0c0c0c0c1e000000337f7f6b6300",
  "00001f333333330000001e3333331e0000003b66663e060f00006e33333e307800003b6e66060f0000003e031e301f00",
  "080c3e0c0c2c18000000333333336e0000003333331e0c000000636b7f7f3600000063361c36630000003333333e301f",
  "00003f190c263f00380c0c070c0c38001818180018181800070c0c380c0c07006e3b000000000000",
})

local GLYPHS = {}
for code = 32, 126 do
  local rows = {}
  for row = 0, 7 do
    local at = (code - 32) * 16 + row * 2 + 1
    rows[row] = tonumber(FONT:sub(at, at + 1), 16)
  end
  GLYPHS[code] = rows
end

local tile_message
do -- PNG encoder. The block also keeps this file under Lua's limit of 200 locals
  local CRC = {}
  for n = 0, 255 do
    local c = n
    for _ = 1, 8 do c = c & 1 == 1 and 0xEDB88320 ~ c >> 1 or c >> 1 end
    CRC[n] = c
  end

  local function crc32(str)
    local c = 0xFFFFFFFF
    for i = 1, #str do c = CRC[(c ~ str:byte(i)) & 255] ~ c >> 8 end
    return c ~ 0xFFFFFFFF
  end

  local function adler32(str)
    local a, b = 1, 0
    for i = 1, #str do
      a = (a + str:byte(i)) % 65521
      b = (b + a) % 65521
    end
    return b << 16 | a
  end

  local function reverse_bits(v, n)
    local out = 0
    for _ = 1, n do out, v = out << 1 | v & 1, v >> 1 end
    return out
  end

  -- One Huffman code for every image. It is the fixed code from RFC 1951 made
  -- valid as a dynamic block, because every captured image uses dynamic blocks.
  -- lengths (from 0) -> symbol -> {bits, length}
  local function huffman(lengths)
    local codes, code = {}, 0
    for len = 1, 9 do
      for sym = 0, #lengths do
        if lengths[sym] == len then
          codes[sym] = {reverse_bits(code, len), len}
          code = code + 1
        end
      end
      code = code << 1
    end
    return codes
  end

  local SYMBOL_LENGTHS, DISTANCE_LENGTHS = {}, {}
  for sym = 0, 285 do
    SYMBOL_LENGTHS[sym] = sym < 144 and 8 or sym < 256 and 9 or sym < 280 and 7 or sym < 284 and 8 or 7
  end
  for sym = 0, 29 do DISTANCE_LENGTHS[sym] = sym < 28 and 5 or 4 end
  local SYMBOLS, DISTANCE_CODES = huffman(SYMBOL_LENGTHS), huffman(DISTANCE_LENGTHS)

  -- length or distance -> {symbol, extra bit count, extra bits}
  local function range_table(max, first_value, first_symbol, group, last)
    local t, value, sym, n = {}, first_value, first_symbol, 0
    while value <= max do
      local extra = math.max(0, n // group - 1)
      for i = 0, (1 << extra) - 1 do t[value + i] = {sym, extra, i} end
      value, sym, n = value + (1 << extra), sym + 1, n + 1
    end
    if last then t[max] = last end
    return t
  end
  local LENGTHS = range_table(258, 3, 257, 4, {285, 0, 0})
  local DISTANCES = range_table(256, 1, 0, 2)

  -- Compresses by repeating the pixel to the left or the row above, which is
  -- all that text on a plain background needs.
  local function zlib(str, stride, pixel)
    -- The header names the smallest window that holds the data, like the captures
    local window = 0
    while 256 << window < #str do window = window + 1 end
    local header = (window << 4 | 8) << 8 | 0x40
    header = header + (31 - header % 31) % 31
    local out, acc, bits = {string.pack(">I2", header)}, 0, 0
    local function put(v, n)
      acc, bits = acc | v << bits, bits + n
      while bits >= 8 do
        out[#out + 1] = string.char(acc & 255)
        acc, bits = acc >> 8, bits - 8
      end
    end
    local function put_code(c) put(c[1], c[2]) end

    put(1 | 2 << 1, 3)                -- final block, dynamic codes
    put(286 - 257, 5); put(30 - 1, 5) -- symbol and distance counts
    -- Codes for the code lengths, in the order RFC 1951 lists them
    local order = {16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4}
    local length_lengths = {[4] = 4, [5] = 4, [7] = 3, [8] = 1, [9] = 2}
    put(#order - 4, 4)
    for _, len in ipairs(order) do put(length_lengths[len] or 0, 3) end
    local all = {}
    for len = 0, 18 do all[len] = length_lengths[len] or 0 end
    local length_codes = huffman(all)
    for sym = 0, 285 do put_code(length_codes[SYMBOL_LENGTHS[sym]]) end
    for sym = 0, 29 do put_code(length_codes[DISTANCE_LENGTHS[sym]]) end

    local function match(i, dist)
      if i <= dist then return 0 end
      local n = 0
      while n < 258 and i + n <= #str and str:byte(i + n) == str:byte(i + n - dist) do n = n + 1 end
      return n
    end
    local i = 1
    while i <= #str do
      local len, dist = match(i, pixel), pixel
      if len < 258 then
        local up = match(i, stride)
        if up > len then len, dist = up, stride end
      end
      if len >= 3 then
        local l, d = LENGTHS[len], DISTANCES[dist]
        put_code(SYMBOLS[l[1]])
        put(l[3], l[2])
        put_code(DISTANCE_CODES[d[1]])
        put(d[3], d[2])
        i = i + len
      else
        put_code(SYMBOLS[str:byte(i)])
        i = i + 1
      end
    end
    put_code(SYMBOLS[256])
    if bits > 0 then out[#out + 1] = string.char(acc & 255) end
    out[#out + 1] = string.pack(">I4", adler32(str))
    return table.concat(out)
  end

  -- rows hold RGBA pixels, or RGB ones if rgb is true
  local function png(rows, w, h, rgb)
    local function chunk(kind, data)
      return string.pack(">I4", #data) .. kind .. data .. string.pack(">I4", crc32(kind .. data))
    end
    local raw = "\0" .. table.concat(rows, "\0") -- each row starts with filter type 0
    return "\x89PNG\r\n\x1a\n"
      .. chunk("IHDR", string.pack(">I4I4BBBBB", w, h, 8, rgb and 2 or 6, 0, 0, 0))
      .. chunk("sBIT", rgb and "\8\8\8" or "\8\8\8\8")
      .. chunk("IDAT", zlib(raw, w * (rgb and 3 or 4) + 1, rgb and 3 or 4))
      .. chunk("IEND", "")
  end

  -- SysEx bytes only hold 7 bits, so each group of 7 bytes follows one byte that
  -- carries their top bits.
  local function pack7(str)
    local out = {}
    for i = 1, #str, 7 do
      local top, group = 0, {str:byte(i, i + 6)}
      for j, v in ipairs(group) do
        top = top | (v >> 7) << (j - 1)
        group[j] = v & 127
      end
      out[#out + 1] = string.char(top, table.unpack(group))
    end
    return table.concat(out)
  end

  function tile_message(tile, rows)
    local function pack(image)
      return pack7(string.pack("<BI2I2I2", 0x20, tile[1], tile[2], #image) .. image)
    end
    local data = pack(png(rows, tile[3], tile[4]))
    if #data > 0x3FFF then -- too long for the length field, so leave out the alpha
      local short = {}
      for y, row in ipairs(rows) do short[y] = row:gsub("(...).", "%1") end
      data = pack(png(short, tile[3], tile[4], true))
    end
    return string.char(0xF0, 0x47, 0x7F, 0x4A, 0x04, #data >> 7, #data & 127) .. data .. "\xF7"
  end
end

local picture -- 80 rows of 160 pixels, each a 3 byte string

local function load_picture()
  picture = nil
  local f = io.open(PICTURE_FILE, "rb")
  if not f then return end
  local data = f:read("a")
  f:close()
  if #data ~= SCREEN_W * SCREEN_H * 3 then return end
  picture = {}
  for y = 0, SCREEN_H - 1 do
    local row = {}
    for x = 1, SCREEN_W do
      local at = (y * SCREEN_W + x - 1) * 3 + 1
      row[x] = data:sub(at, at + 2)
    end
    picture[y + 1] = row
  end
end

-- Transport icons are characters 1 to 5. inside(x, y) says whether a point is
-- part of the icon, with x and y from -1 to 1.
local function in_circle(x, y) return x * x + y * y <= 0.8 end
local ICONS = {
  {color = "\170\180\190", inside = function(x, y) return math.abs(x) < 0.76 and math.abs(y) < 0.76 end},
  {color = "\70\230\90", inside = function(x, y) return x > -0.7 and math.abs(y) <= (0.9 - x) * 0.56 end},
  {color = "\255\190\60", inside = function(x, y)
    return math.abs(x) > 0.24 and math.abs(x) < 0.76 and math.abs(y) < 0.76
  end},
  {color = "\255\60\50", inside = in_circle},
  {color = "\255\60\50", inside = function(x, y) -- overdub: record with a plus cut out
    local ax, ay = math.abs(x), math.abs(y)
    return in_circle(x, y) and not (ax < 0.13 and ay < 0.5 or ay < 0.13 and ax < 0.5)
  end},
}
local STATE_NAMES = {"STOPPED", "PLAYING", "PAUSED", "RECORDING", "OVERDUB"}

local function play_state()
  local p = r.GetPlayState()
  if p & 4 == 4 then return overdub and 5 or 4 end
  if p & 2 == 2 then return 3 end
  return p & 1 == 1 and 2 or 1
end

local function song_position()
  return r.GetPlayState() & 1 == 1 and r.GetPlayPosition() or r.GetCursorPosition()
end

local FIELDS = {
  icon = function() return string.char(play_state()) end,
  state = function()
    local n = play_state()
    return STATE_NAMES[n], ICONS[n].color
  end,
  position = function() return (r.format_timestr_pos(song_position(), "", 2):gsub("%.%d+$", "")) end,
  time = function()
    local t = math.max(0, song_position())
    return ("%d:%02d"):format(t // 60, t % 60 // 1)
  end,
  tempo = function() return ("%.1f BPM"):format(r.Master_GetTempo()) end,
  track = function()
    local t = sel_track()
    if not t then return "No track" end
    local num = math.floor(r.GetMediaTrackInfo_Value(t, "IP_TRACKNUMBER"))
    if num < 1 then return "Master" end
    local _, name = r.GetSetMediaTrackInfo_String(t, "P_NAME", "", false)
    return name == "" and "Track " .. num or num .. " " .. name
  end,
  project = function() return (r.GetProjectName(0):gsub("%.[Rr][Pp][Pp]$", "")) end,
  bank = function() return "Bank " .. BANKS[bank] end,
  last = function() return last_text, "\255\178\62" end,
}
local FIELD_HELP = "Fields: {icon} {state} {position} {time} {tempo} {track} {project} {bank} {last}"

-- Large text if it fits on one line, otherwise small text on up to two lines
local function draw_line(rows, str, top, color)
  local size = #str <= 10 and 2 or 1
  local function plot(x, y, c)
    if x >= 1 and x <= SCREEN_W and y >= 1 and y <= SCREEN_H then rows[y][x] = c end
  end
  local lines = {str}
  if #str > 20 then
    local cut = str:sub(1, 21):match("^.*()%s") or 21
    lines = {str:sub(1, cut - 1), (str:sub(cut):gsub("^%s+", ""):sub(1, 20))}
  end
  local y0 = top + (20 - #lines * 8 * size) // 2
  -- A shadow first, so the text is readable on a picture
  for pass = picture and 1 or 2, 2 do
    local shift, c = pass == 1 and 1 or 0, pass == 1 and BLACK or color
    for n, line in ipairs(lines) do
      for i = 1, #line do
        local code = line:byte(i)
        local icon = ICONS[code]
        if icon then
          local cells = 8 * size
          for y = 1, cells do
            for x = 1, cells do
              if icon.inside((2 * x - 1) / cells - 1, (2 * y - 1) / cells - 1) then
                plot((i - 1) * cells + x + shift, y0 + (n - 1) * 8 + y + shift, pass == 1 and BLACK or icon.color)
              end
            end
          end
        end
        local glyph = icon and GLYPHS[32] or GLYPHS[code] or GLYPHS[63]
        for row = 0, 7 do
          for col = 0, 7 do
            if glyph[row] >> col & 1 == 1 then
              for dy = 1, size do
                for dx = 1, size do
                  plot(((i - 1) * 8 + col) * size + dx + shift,
                    y0 + ((n - 1) * 8 + row) * size + dy + shift, c)
                end
              end
            end
          end
        end
      end
    end
  end
end

local screen_rows, screen_key
local screen_version = 0 -- goes up when the picture on the screen changes

local function compose_screen()
  local lines, key = {}, {picture and tostring(picture) or ""}
  for i = 1, 4 do
    local color = WHITE
    -- The font only has plain ASCII
    local function plain(str) return (str:gsub("[\194-\244][\128-\191]*", "?"):gsub("%c", " ")) end
    local str = plain(cfg["line" .. i]):gsub("{(%w+)}", function(name)
      local field = FIELDS[name]
      if not field then return end
      local value, field_color = field()
      color = field_color or color
      return name == "icon" and value or plain(value)
    end)
    lines[i] = {str, color}
    key[#key + 1] = str .. color
  end
  key = table.concat(key, "\n")
  local testing = r.time_precise() < test_until
  if testing then key = "test" end
  if key == screen_key then return end
  screen_key, screen_version = key, screen_version + 1
  screen_rows = {}
  for y = 1, SCREEN_H do
    local row = {}
    for x = 1, SCREEN_W do row[x] = testing and "\255\0\0" or picture and picture[y][x] or BLACK end
    screen_rows[y] = row
  end
  if testing then return end
  for i, line in ipairs(lines) do draw_line(screen_rows, line[1], (i - 1) * 20, line[2]) end
end

local function tile_rows(source, tile)
  local rows = {}
  for y = 1, tile[4] do
    local rgb = table.concat(source[tile[2] + y], "", tile[1] + 1, tile[1] + tile[3])
    rows[y] = rgb:gsub("...", "%0\255") -- opaque
  end
  return rows
end

-- Sends the whole image, one tile per call, whenever it changes. Also sends it
-- again now and then, in case the controller missed some of it.
local tile_cache = {} -- tile number -> {content=, message=}
local function update_screen()
  if cfg.screen ~= "1" then return end
  if cycle_is(4) or not screen_rows then compose_screen() end
  if not out_dev or not r.SendMIDIMessageToHardware then return end
  local now = r.time_precise()
  if not frame or frame.next > #TILES and (frame.version ~= screen_version or now > frame.again) then
    frame = {version = screen_version, rows = screen_rows, next = 1, again = now + 10}
  end
  local i = frame.next
  if i > #TILES then return end
  local rows = tile_rows(frame.rows, TILES[i])
  local content = table.concat(rows)
  if not tile_cache[i] or tile_cache[i].content ~= content then
    tile_cache[i] = {content = content, message = tile_message(TILES[i], rows)}
  end
  r.SendMIDIMessageToHardware(out_dev, tile_cache[i].message)
  frame.next = i + 1
end

local function clear_screen()
  if not out_dev or not frame or not r.SendMIDIMessageToHardware then return end
  local blank = {}
  for y = 1, SCREEN_H do
    blank[y] = {}
    for x = 1, SCREEN_W do blank[y][x] = BLACK end
  end
  for _, tile in ipairs(TILES) do
    r.SendMIDIMessageToHardware(out_dev, tile_message(tile, tile_rows(blank, tile)))
  end
  frame = nil
end

------------------------------------------------------------------------------
-- Input from the controller
------------------------------------------------------------------------------

local function editing() return visible and edit_mode or prompt ~= nil end

-- Notes go to the same place as REAPER's virtual MIDI keyboard, on channel 1
local function stop_note(h)
  if h and h.note then
    r.StuffMIDIMessage(0, 0x80, h.note, 0)
    h.note = nil
  end
end

local function release_all()
  for _, h in pairs(held) do stop_note(h) end
  held, hw_shift = {}, false
end

local plain_input = false -- the MPC is also a normal MIDI input for tracks
local warned = false

local function press(id, velocity)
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
  stop_note(held[id])
  held[id] = {map = m, next = r.time_precise() + 0.4}
  if m and m.type == "func" and m.id == "note" then
    last_text = short_name(m)
    held[id].note = m.arg or 1
    r.StuffMIDIMessage(0, 0x90, held[id].note, velocity)
    if plain_input and not warned then
      warned = true
      say("Tracks may also hear the pad's own note. Turn off Enable input for the MPC in Preferences > MIDI Inputs", 15)
    end
  elseif m then
    last_text = short_name(m)
    run_map(m)
  end
end

local function release(id)
  stop_note(held[id])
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
  if m then
    last_text = short_name(m)
    for _ = 1, math.min(steps, 8) do run_map(m) end
  end
end

local strip_active -- slider being moved, so the release can finish the same one
local function apply_strip(done)
  if strip_value and not editing() then
    local m = maps[key_for("strip", hw_shift)]
    local f = m and FUNCS[m.id]
    if f and f.slider then
      strip_active = {f = f.slider, value = strip_value / 127, arg = m.arg or 1}
      f.slider.set(strip_active.value, false, strip_active.arg)
      last_text = ("%s %d%%"):format(map_name(m), strip_value * 100 // 127)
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
    if down then press(id, b3) else release(id) end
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
    events[#events + 1] = {buf, dev & 0xFFFF, dev & 0x10000 == 0}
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
        plain_input = events[n][3]
        -- Releases and pad pressure would hide the more useful messages
        local kind = b1 & 0xF0
        if kind ~= 0x80 and kind ~= 0xA0 and kind ~= 0xD0 and not (kind == 0x90 and b3 == 0) then
          monitor = describe_midi(b1, b2, b3)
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
    if h.map and h.map.rep and not h.note and now >= h.next then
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
  release_all()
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
    local f = FUNCS[id]
    local default = by_id[selected].pad or 1
    if f.parse then default = note_name(35 + default) end
    local ok, text = r.GetUserInputs(FUNCS[id].name, 1, FUNCS[id].arg, tostring(default))
    arg = ok and (f.parse or function(v) return math.tointeger(tonumber(v)) end)(text)
    skip_pending_midi()
    if not ok then return end
    if f.parse and not arg then return say("Please enter a note from 0 to 127, or a name such as C2") end
    if not arg or arg < 1 and not f.parse then return say("Please enter a whole number from 1 up") end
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

local function edit_screen_text()
  local sep = "\n"
  local captions = {"Line 1", "Line 2", "Line 3", "Line 4", "extrawidth=220", "separator=" .. sep}
  local ok, values = r.GetUserInputs(FIELD_HELP, 4,
    table.concat(captions, ","), table.concat({cfg.line1, cfg.line2, cfg.line3, cfg.line4}, sep))
  if not ok then return end
  local i = 0
  for line in (values .. sep):gmatch("(.-)" .. sep) do
    i = i + 1
    if i <= 4 then cfg["line" .. i] = line:gsub("[\t\r]", " ") end
  end
end

local function choose_picture()
  local ok, path = r.GetUserFileNameForRead("", "Picture for the MPC screen (PNG or JPG)", "png")
  if not ok then return end
  if gfx.loadimg(2, path) < 0 then return say("REAPER could not open that picture") end
  local w, h = gfx.getimgdim(2)
  if w < 1 or h < 1 then return say("REAPER could not open that picture") end
  -- Fill the screen and cut off what sticks out
  local zoom = math.max(SCREEN_W / w, SCREEN_H / h)
  local sw, sh = SCREEN_W / zoom, SCREEN_H / zoom
  gfx.setimgdim(3, -1, -1)
  gfx.setimgdim(3, SCREEN_W, SCREEN_H)
  gfx.dest = 3
  gfx.set(0, 0, 0, 1)
  gfx.rect(0, 0, SCREEN_W, SCREEN_H, 1)
  gfx.blit(2, 1, 0, (w - sw) / 2, (h - sh) / 2, sw, sh, 0, 0, SCREEN_W, SCREEN_H)
  local data = {}
  for y = 0, SCREEN_H - 1 do
    for x = 0, SCREEN_W - 1 do
      gfx.x, gfx.y = x, y
      local R, G, B = gfx.getpixel()
      data[#data + 1] = string.char(R * 255 // 1 | 0, G * 255 // 1 | 0, B * 255 // 1 | 0)
    end
  end
  gfx.dest = -1
  gfx.setimgdim(2, -1, -1)
  r.RecursiveCreateDirectory(DATA_DIR, 0)
  local f, err = io.open(PICTURE_FILE, "wb")
  if not f then return say("Could not save the picture: " .. tostring(err)) end
  f:write(table.concat(data))
  f:close()
  load_picture()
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
  items[#items + 1] = ">MPC screen"
  add((cfg.screen == "1" and "!" or "") .. "Use the MPC screen", function()
    cfg.screen = cfg.screen == "1" and "0" or "1"
    if cfg.screen == "0" then clear_screen() end
  end)
  add("Test the screen and pads", function()
    if not r.SendMIDIMessageToHardware then
      return say("REAPER " .. r.GetAppVersion() .. " is too old for the pad lights and the screen", 20)
    end
    test_until = r.time_precise() + 8
    say("For 8 seconds, the MPC's screen and all 16 pads should be red", 8)
  end)
  add("Edit the text...", edit_screen_text)
  add("Choose a picture...", choose_picture)
  add((picture and "" or "#") .. "Remove the picture", function()
    os.remove(PICTURE_FILE)
    load_picture()
  end)
  add("<Restore the default text", function()
    for i, line in ipairs(DEFAULT_LINES) do cfg["line" .. i] = line end
  end)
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

local W, H = 1240, 756

-- Where each control is drawn: id -> {x, y, w, h}. Follows the front panel in
-- Akai's user guide, with wider buttons so the action names fit.
local LAYOUT = {}
do
  local function place(id, x, y, w, h) LAYOUT[id] = {x, y, w, h} end
  local top, height = 54, 516

  local left = {"n11", "n0", "n35", "n36", "n37", "n38", "n39", "n122", "n4", "n40", "n9"}
  for i, id in ipairs(left) do
    place(id, 16, top + (i - 1) * height / #left, 112, height / #left - 4)
  end

  place("strip", 136, top, 72, 430)
  place("n78", 136, top + 436, 72, height - 440)

  for i = 1, 16 do -- pad 1 is at the bottom left
    place("p" .. i, 216 + (i - 1) % 4 * 119, 88 + (3 - (i - 1) // 4) * 120.5, 113, 116.5)
  end

  local x0, col, row = 704, 132, height / 9
  local function cell(id, c, r_) place(id, x0 + c * col, top + r_ * row, 124, row - 5) end
  cell("n13", 0, 1); cell("n42", 3, 1)
  cell("n14", 0, 2); cell("n33", 3, 2)
  cell("n50", 0, 3); cell("n34", 3, 3)
  cell("n49", 0, 4); cell("n55", 1, 4); cell("n54", 2, 4); cell("n79", 3, 4)
  cell("n114", 0, 5); cell("n12", 1, 5); cell("n66", 2, 5); cell("n67", 3, 5)
  cell("n52", 0, 6); cell("n15", 1, 6); cell("n75", 2, 6); cell("n53", 3, 6)
  for i, id in ipairs({"jogL", "n111", "jogR"}) do
    place(id, x0 + col + (i - 1) * 86, 160, 84, 118)
  end
  local y = top + 7 * row
  place("n68", x0, y, 92, row - 5); place("n69", x0 + 94, y, 92, row - 5)
  place("n70", x0 + 194, y, 132, row - 5)
  place("n71", x0 + 334, y, 92, row - 5); place("n72", x0 + 428, y, 92, row - 5)
  for i, id in ipairs({"n73", "n80", "n81", "n82", "n83"}) do
    place(id, x0 + (i - 1) * 105.6, top + 8 * row, 97.6, row - 5)
  end
end
-- Buttons the script doesn't know go in the free corners beside the screen
local EXTRA_SPOTS = {{704, 54, 60, 52}, {768, 54, 60, 52}, {1100, 54, 60, 52}, {1164, 54, 60, 52}}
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
  local ty = y + (c.pad and 9 or 4) -- pads have a colour bar on top
  text(c.name, x + 7, ty, w - 12, 0xFFFFFF)
  font(12)
  local label = shift_key and "Second layer" or m and map_name(m) or "-"
  text(label, x + 7, ty + 14, w - 12, m and 0xB9C2CC or 0x767C84, math.max(1, (h - 18) // 12 | 0))
  if over(x, y, w, h) and clicked then selected = id end
end

-- Shows what the MPC screen shows. Drawn to image 1 only when it changes.
local preview_version
local function draw_preview(x, y)
  if cfg.screen ~= "1" or not screen_rows then return end
  if preview_version ~= screen_version then
    preview_version = screen_version
    gfx.setimgdim(1, SCREEN_W, SCREEN_H)
    gfx.dest = 1
    for row = 1, SCREEN_H do
      local pixels, from = screen_rows[row], 1
      for col = 2, SCREEN_W + 1 do
        if pixels[col] ~= pixels[from] then
          local R, G, B = pixels[from]:byte(1, 3)
          gfx.set(R / 255, G / 255, B / 255, 1)
          gfx.rect(from - 1, row - 1, col - from, 1, 1)
          from = col
        end
      end
    end
    gfx.dest = -1
  end
  gfx.set(1, 1, 1, 1)
  gfx.blit(1, 1, 0, 0, 0, SCREEN_W, SCREEN_H, px(x), px(y), px(SCREEN_W), px(SCREEN_H))
  box(x - 1, y - 1, SCREEN_W + 2, SCREEN_H + 2, 0x4A4F57)
  font(12)
  text("MPC screen (click to edit)", x + 6, y + 84, 160, 0x9AA3AD)
  if over(x, y, SCREEN_W, SCREEN_H) and clicked then
    edit_screen_text()
    maps_changed()
    skip_pending_midi()
  end
end

local function draw_details(y)
  box(16, y, W - 32, 122, 0x1F2226, true)
  local c = by_id[selected]
  local key = key_for(selected, view_shift)
  local m = maps[key]
  local where = c.name .. (c.pad and ", bank " .. BANKS[bank] or "") .. (view_shift and ", with Shift" or "")
  font(18, true)
  text(where, 30, y + 12, 400, 0xFFFFFF)
  font(14)
  text(control_midi(c), 440, y + 15, 400, 0x9AA3AD)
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
      not m or strip or turns or m.id == "note") then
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
  if ui_button("EDIT", 16, 12, 80, 30, edit_mode) then
    release_all()
    edit_mode = true
  end
  if ui_button("LIVE", 96, 12, 80, 30, not edit_mode) then edit_mode, view_shift = false, false end
  font(14)
  text(edit_mode and "Touch a control on the MPC to select it" or "The MPC runs your assignments",
    190, 18, 330, 0xB9C2CC)
  if ui_button("Normal", 540, 12, 90, 30, not view_shift) then view_shift = false end
  if ui_button("With Shift", 630, 12, 100, 30, view_shift, cfg.shift_mod ~= "1") then view_shift = true end
  if ui_button("Hide window", 1010, 12, 110, 30) then visible = false end
  if ui_button("Settings", 1130, 12, 94, 30) then settings_menu(px(1130), px(42)) end

  for i, name in ipairs(BANKS) do
    if ui_button("Bank " .. name, 216 + (i - 1) * 59.5, 54, 55, 28, bank == i) then bank = i end
  end
  for id, at in pairs(LAYOUT) do draw_cell(id, table.unpack(at)) end
  local extra = 0
  for _, c in ipairs(controls) do
    if not LAYOUT[c.id] and extra < #EXTRA_SPOTS then
      extra = extra + 1
      draw_cell(c.id, table.unpack(EXTRA_SPOTS[extra]))
    end
  end
  draw_preview(884, 54)

  draw_details(584)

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
  text(dev, 18, 722, W - 36, problem and 0xFFB23E or 0x9AA3AD)
  gfx.update()
end

local function open_window()
  gfx.ext_retina = 1
  preview_version = nil
  local w = tonumber(r.GetExtState(EXT, "width")) or W
  local h = tonumber(r.GetExtState(EXT, "height")) or H
  local x = tonumber(r.GetExtState(EXT, "x")) or 80
  local y = tonumber(r.GetExtState(EXT, "y")) or 80
  gfx.init(TITLE .. " " .. VERSION, w, h, tonumber(r.GetExtState(EXT, "dock")) or 0, x, y)
  visible, edit_mode = true, true
end

local function close_window()
  local dock, x, y, w, h = gfx.dock(-1, 0, 0, 0, 0)
  if w and w > 100 and h > 100 then
    for k, v in pairs({dock = dock, x = x, y = y, width = w, height = h}) do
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

local window_open = false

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
  check_overdub()
  if cycle % 2 == 0 then update_lights() end
  update_screen()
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
  release_all()
  if window_open then close_window() end
  if overdub then end_overdub() end
  if not replaced() then
    lights_off()
    clear_screen()
  end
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
  load_picture()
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
