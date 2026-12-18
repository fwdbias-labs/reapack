-- @description FWDBIAS Split-Kit Guitar Groove Align
-- @author Josh Caldwell (FWDBIAS Labs)
-- @version 1.0.0
-- @changelog
--   + Initial release.
-- @about
--   Aligns drum MIDI kicks and snare backbeats to a live rhythm guitar audio item directly inside REAPER, with zero external dependencies.
--
--   Why split-kit: acoustic and electric guitar strums have 15-40ms of pick-drag smear above 300 Hz. Running a 2-pole Butterworth low-pass filter (default 180 Hz) isolates the low-end chord changes and palm-muted accents so kicks lock to real rhythmic weight. Hi-hats, rides, toms, cymbals, and snare ghost notes stay untouched, and MIDI velocities are always preserved.
--
--   Note: the Snare Macro Offset (default +8 ms) shifts all non-ghost snare hits globally so you can push the backbeat slightly laid-back (+ms) or driving (-ms), even on hits without a nearby guitar anchor.
--
--   Usage: select one rhythm guitar audio item and one drum MIDI item, then run this action.
--
--   Shared as-is under the MIT License. Developed with agentic programming tools.

local KICK_PITCHES = { [35] = true, [36] = true }
local SNARE_PITCHES = { [37] = true, [38] = true, [40] = true }

local function extract_guitar_anchors(audio_item, lpf_hz)
  local take = reaper.GetActiveTake(audio_item)
  if not take then return {} end

  local item_pos = reaper.GetMediaItemInfo_Value(audio_item, "D_POSITION")
  local item_len = reaper.GetMediaItemInfo_Value(audio_item, "D_LENGTH")
  if item_len <= 0 then return {} end

  local src = reaper.GetMediaItemTake_Source(take)
  local sr = reaper.GetMediaSourceSampleRate(src)
  if sr <= 0 then sr = 44100 end
  local nch = reaper.GetMediaSourceNumChannels(src)
  if nch <= 0 then nch = 1 end

  local accessor = reaper.CreateTakeAudioAccessor(take)
  if not accessor then return {} end

  -- 2-pole Butterworth low-pass biquad coefficients at lpf_hz
  local w0 = 2.0 * math.pi * lpf_hz / sr
  local cos_w0 = math.cos(w0)
  local sin_w0 = math.sin(w0)
  local alpha = sin_w0 / math.sqrt(2.0)
  local b0 = (1.0 - cos_w0) * 0.5
  local b1 = 1.0 - cos_w0
  local b2 = (1.0 - cos_w0) * 0.5
  local a0 = 1.0 + alpha
  local a1 = -2.0 * cos_w0
  local a2 = 1.0 - alpha
  b0, b1, b2, a1, a2 = b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0

  -- Process in 2-second chunks, computing 5ms RMS envelope of LPF signal
  local hop_samples = math.max(1, math.floor(sr * 0.005))
  local hop_sec = hop_samples / sr
  local chunk_sec = 2.0
  local chunk_samples = math.floor(sr * chunk_sec)
  local buf = reaper.new_array(chunk_samples * nch)

  local x1, x2, y1, y2 = 0.0, 0.0, 0.0, 0.0
  local env = {}
  local env_count = 0
  local acc_sq = 0.0
  local acc_n = 0

  local t = 0.0
  while t < item_len do
    local rem_sec = math.min(chunk_sec, item_len - t)
    local n_samp = math.floor(rem_sec * sr)
    if n_samp <= 0 then break end
    buf.clear()
    reaper.GetAudioAccessorSamples(accessor, sr, nch, t, n_samp, buf)
    local tbl = buf.table(1, n_samp * nch)
    for i = 0, n_samp - 1 do
      local mono = 0.0
      for c = 1, nch do
        mono = mono + (tbl[i * nch + c] or 0.0)
      end
      mono = mono / nch

      local y = b0 * mono + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
      x2, x1 = x1, mono
      y2, y1 = y1, y

      acc_sq = acc_sq + y * y
      acc_n = acc_n + 1
      if acc_n >= hop_samples then
        env_count = env_count + 1
        env[env_count] = math.sqrt(acc_sq / acc_n)
        acc_sq = 0.0
        acc_n = 0
      end
    end
    t = t + rem_sec
  end

  reaper.DestroyAudioAccessor(accessor)

  if env_count < 4 then return {} end

  -- Positive half-wave onset flux on low-passed envelope
  local flux = {}
  flux[1] = 0.0
  local flux_sum = 0.0
  for i = 2, env_count do
    local d = env[i] - env[i - 1]
    local f = d > 0.0 and d or 0.0
    flux[i] = f
    flux_sum = flux_sum + f
  end
  local global_mean = flux_sum / env_count

  -- Adaptive local peak picking (local window +/- 250ms, min peak gap 90ms)
  local half_win = math.floor(0.25 / hop_sec)
  local min_gap = math.floor(0.09 / hop_sec)
  local anchors = {}
  local last_peak = -min_gap

  for i = 2, env_count - 1 do
    local f = flux[i]
    if f > flux[i - 1] and f >= flux[i + 1] and (i - last_peak) >= min_gap then
      local w0_i = math.max(1, i - half_win)
      local w1_i = math.min(env_count, i + half_win)
      local loc_sum = 0.0
      for k = w0_i, w1_i do loc_sum = loc_sum + flux[k] end
      local loc_mean = loc_sum / (w1_i - w0_i + 1)
      local thresh = math.max(loc_mean * 1.65, global_mean * 1.15, 1e-5)
      if f >= thresh then
        -- Compensate ~4ms group delay of the 2-pole Butterworth LPF
        local anchor_t = item_pos + (i - 1) * hop_sec - 0.004
        anchors[#anchors + 1] = anchor_t
        last_peak = i
      end
    end
  end

  return anchors
end

local function find_nearest_anchor(anchors, target_t, window_sec)
  local lo, hi = 1, #anchors
  if hi == 0 then return nil end
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    if anchors[mid] < target_t then
      lo = mid + 1
    else
      hi = mid
    end
  end
  local best = nil
  local best_dist = window_sec + 1.0
  for idx = math.max(1, lo - 1), math.min(#anchors, lo + 1) do
    local d = math.abs(anchors[idx] - target_t)
    if d <= window_sec and d < best_dist then
      best_dist = d
      best = anchors[idx]
    end
  end
  return best
end

local function main()
  local sel_count = reaper.CountSelectedMediaItems(0)
  if sel_count ~= 2 then
    reaper.ShowMessageBox(
      "Select exactly TWO items:\n1. Your rhythm guitar AUDIO item\n2. Your target drum MIDI item",
      "FWDBIAS Split-Kit Guitar Groove Align", 0
    )
    return
  end

  local audio_item, midi_item = nil, nil
  for i = 0, sel_count - 1 do
    local it = reaper.GetSelectedMediaItem(0, i)
    local tk = reaper.GetActiveTake(it)
    if tk then
      if reaper.TakeIsMIDI(tk) then
        midi_item = it
      else
        audio_item = it
      end
    end
  end

  if not audio_item or not midi_item then
    reaper.ShowMessageBox(
      "Could not find both an AUDIO item and a MIDI item in your selection.",
      "FWDBIAS Split-Kit Guitar Groove Align", 0
    )
    return
  end

  local ok, ret = reaper.GetUserInputs(
    "FWDBIAS Split-Kit Guitar Groove Align", 6,
    "LPF Cutoff (Hz, 150-200),Anchor Window (+/- ms),Kick Pull (%, 75-100),Snare Pull (%, 40-65),Snare Macro Offset (ms, +late/-early),Snare Ghost Vel Cutoff (< untouched)",
    "180,40,85,55,8,45"
  )
  if not ok then return end

  local lpf_hz, win_ms, kick_pct, snare_pct, snare_off_ms, ghost_vel =
    ret:match("([^,]+),([^,]+),([^,]+),([^,]+),([^,]+),([^,]+)")
  lpf_hz = math.max(40, math.min(2000, tonumber(lpf_hz) or 180))
  local win_sec = math.max(0.005, (tonumber(win_ms) or 40) / 1000.0)
  local kick_pull = math.max(0.0, math.min(1.0, (tonumber(kick_pct) or 85) / 100.0))
  local snare_pull = math.max(0.0, math.min(1.0, (tonumber(snare_pct) or 55) / 100.0))
  local snare_off_sec = (tonumber(snare_off_ms) or 8) / 1000.0
  ghost_vel = tonumber(ghost_vel) or 45

  reaper.Undo_BeginBlock()

  local anchors = extract_guitar_anchors(audio_item, lpf_hz)
  if #anchors == 0 then
    reaper.Undo_EndBlock("FWDBIAS Split-Kit Guitar Groove Align (no anchors)", -1)
    reaper.ShowMessageBox("No low-pass guitar anchors detected.", "FWDBIAS Split-Kit Guitar Groove Align", 0)
    return
  end

  local midi_take = reaper.GetActiveTake(midi_item)
  local _, note_cnt, _, _ = reaper.MIDI_CountEvts(midi_take)

  local kicks_moved, snares_moved, ghosts_kept, cymbals_kept = 0, 0, 0, 0

  for i = 0, note_cnt - 1 do
    local ok_n, sel, muted, startppq, endppq, chan, pitch, vel = reaper.MIDI_GetNote(midi_take, i)
    if ok_n then
      local note_t = reaper.MIDI_GetProjTimeFromPPQPos(midi_take, startppq)
      local note_end_t = reaper.MIDI_GetProjTimeFromPPQPos(midi_take, endppq)
      local dur_t = math.max(0.02, note_end_t - note_t)

      if KICK_PITCHES[pitch] then
        local anchor = find_nearest_anchor(anchors, note_t, win_sec)
        if anchor then
          local new_t = note_t + (anchor - note_t) * kick_pull
          local new_startppq = reaper.MIDI_GetPPQPosFromProjTime(midi_take, new_t)
          local new_endppq = reaper.MIDI_GetPPQPosFromProjTime(midi_take, new_t + dur_t)
          reaper.MIDI_SetNote(midi_take, i, sel, muted, new_startppq, new_endppq, chan, pitch, vel, true)
          kicks_moved = kicks_moved + 1
        end
      elseif SNARE_PITCHES[pitch] then
        if vel < ghost_vel then
          ghosts_kept = ghosts_kept + 1
        else
          local anchor = find_nearest_anchor(anchors, note_t, win_sec)
          local new_t = note_t
          if anchor then
            new_t = note_t + (anchor - note_t) * snare_pull
          end
          new_t = new_t + snare_off_sec
          local new_startppq = reaper.MIDI_GetPPQPosFromProjTime(midi_take, new_t)
          local new_endppq = reaper.MIDI_GetPPQPosFromProjTime(midi_take, new_t + dur_t)
          reaper.MIDI_SetNote(midi_take, i, sel, muted, new_startppq, new_endppq, chan, pitch, vel, true)
          snares_moved = snares_moved + 1
        end
      else
        -- Hi-hats, rides, toms, cymbals: 0% timing adjustment
        cymbals_kept = cymbals_kept + 1
      end
    end
  end

  reaper.MIDI_Sort(midi_take)
  reaper.UpdateArrange()
  reaper.Undo_EndBlock("FWDBIAS: Split-Kit Guitar Groove Align", -1)

  reaper.ShowMessageBox(
    string.format(
      "Split-Kit Groove Lock Complete!\n\nGuitar LPF Anchors (%d Hz): %d\nKicks pulled (%.0f%%): %d\nSnare backbeats pulled (%.0f%%, %+.1f ms): %d\nSnare ghosts (<%d vel) untouched: %d\nHats/Rides/Toms/Cymbals untouched (0%%): %d\nVelocities preserved: 100%%",
      lpf_hz, #anchors, kick_pull * 100, kicks_moved, snare_pull * 100, snare_off_sec * 1000, snares_moved, ghost_vel, ghosts_kept, cymbals_kept
    ),
    "FWDBIAS Split-Kit Guitar Groove Align", 0
  )
end

main()
