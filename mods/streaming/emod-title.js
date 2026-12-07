// SPDX-License-Identifier: GPL-3.0-or-later
// Streaming mod: which deck's track is the stream's now-playing title. Plain JavaScript, no Engine or QML in it: emod.qml samples
// every deck once a second and passes the samples here. A host test can run it under Node.
//
//   var rule = create()
//   update(rule, nowMs, decks) -> the title to send now, or null. decks: one object per deck, in deck order:
//     playing  bool      the deck plays
//     meterDb  number    the channel meter, dB (post-EQ, pre-filter and fader; -Infinity when paused or all EQs are killed)
//     gainDb   number    the post-crossfade gain, dB (fader x crossfader x the X Fader switch; -60 when closed or cut)
//     filter   number    the filter knob, 0 low-pass extreme, 0.5 centre, 1 high-pass extreme
//     artist, title      the track's text as Engine shows it ("" when none)
//     track    string    what identifies the loaded track ("" when none is loaded)
//
// The rule, a sticky incumbent: with no title yet, the first deck audible for FIRST_MS takes it. After that a challenger takes
// it once it has been audible for TAKEOVER_MS and the incumbent has stopped, been ejected or loaded another track, or has
// been inaudible for INCUMBENT_SILENT_MS. A deck that isn't audible never takes it. A track with no title changes nothing, the
// same text is never returned twice in a row, and when every deck stops the last title stays.
.pragma library

var FIRST_MS = 5000  // Audible this long gives the first title
var TAKEOVER_MS = 5000  // A challenger audible this long can take over
var INCUMBENT_SILENT_MS = 15000  // An incumbent inaudible this long can be taken over
var METER_WINDOW_MS = 3000  // The meter counts by its highest reading over this window, so a quiet second isn't silence
var AUDIBLE_DB = -40  // Above this, on the meter and the gain, a deck can be heard
var HIGHPASS_MARGIN = 0.05  // The filter this close to its high-pass extreme silences the deck. The low-pass extreme doesn't

function create() {
	return { decks: [], incumbent: null, sent: null }
}

function deckState(rule, i) {
	if (!rule.decks[i])
		rule.decks[i] = { meter: [], track: "", audibleSince: null, inaudibleSince: null }
	return rule.decks[i]
}

function audible(d, s, now) {
	var loudest = -Infinity
	for (var i = 0; i < d.meter.length; i++)
		loudest = Math.max(loudest, d.meter[i].db)
	return s.playing && loudest > AUDIBLE_DB && s.gainDb > AUDIBLE_DB && s.filter < 1 - HIGHPASS_MARGIN
}

function text(s) {
	if (!s.title)
		return ""
	return s.artist ? s.artist + " - " + s.title : s.title
}

function update(rule, now, decks) {
	var i, d, s
	for (i = 0; i < decks.length; i++) {
		d = deckState(rule, i)
		s = decks[i]
		if (s.track !== d.track) {  // Another track, or none: what was heard was the old one
			d.track = s.track
			d.meter = []
			d.audibleSince = null
			d.inaudibleSince = null
		}
		d.meter.push({ t: now, db: s.meterDb })
		while (d.meter.length && d.meter[0].t <= now - METER_WINDOW_MS)
			d.meter.shift()
		if (audible(d, s, now)) {
			if (d.audibleSince === null)
				d.audibleSince = now
			d.inaudibleSince = null
		} else {
			d.audibleSince = null
			if (d.inaudibleSince === null)
				d.inaudibleSince = now
		}
	}

	var inc = rule.incumbent
	var open = inc === null
	if (inc !== null) {
		s = decks[inc.deck]
		d = rule.decks[inc.deck]
		open = !s || !s.playing || !s.track || s.track !== inc.track
			|| (d.inaudibleSince !== null && now - d.inaudibleSince >= INCUMBENT_SILENT_MS)
	}
	if (!open)
		return null

	var need = inc === null ? FIRST_MS : TAKEOVER_MS
	var best = -1
	for (i = 0; i < decks.length; i++) {
		d = rule.decks[i]
		if (inc !== null && i === inc.deck && decks[i].track === inc.track)
			continue  // The incumbent can't take over from itself
		if (d.audibleSince !== null && now - d.audibleSince >= need
			&& (best < 0 || d.audibleSince < rule.decks[best].audibleSince))
			best = i
	}
	if (best < 0)
		return null
	rule.incumbent = { deck: best, track: decks[best].track }
	var t = text(decks[best])
	if (t === "" || t === rule.sent)
		return null
	rule.sent = t
	return t
}
