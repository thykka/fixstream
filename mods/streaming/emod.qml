// SPDX-License-Identifier: GPL-3.0-or-later
// The stream's UI, loaded by Engine's main view (engine-patch.py, patch stream-ui), so its ids are in scope: a Stream toggle
// and the reason in the recording screen's title bar, and the state's icon there and in the status bar. It asks the control
// script over 127.0.0.1 and polls only while a stream is on. Anything wrong here only costs this UI: Engine logs it and goes on.
// While a stream is on, it also samples the decks once a second and posts the now-playing title that emod-title.js picks.
import QtQuick 2.12
import Planck 1.0
import EngineOS.UI.Controls 1.0
import EngineOS.UI.Style 1.0
import "emod-title.js" as TitleRule

Item {
	id: stream

	property string streamState: "off"
	property string reason: ""
	property int posts: 0  // A status answer sent before the latest tap is stale
	property bool posting: false  // Tapping again before the script answered could start and stop out of order
	property bool lost: false  // The control script stopped answering: keep asking, the stream may still be on
	readonly property bool on: streamState === "live" || streamState === "reconnecting"
	readonly property color stateColor: streamState === "live" ? Style.systemGreen01Color
		: streamState === "reconnecting" ? Style.systemYellow01Color : Style.systemRed01Color
	readonly property string iconUrl: "qrc:/Skins/EmbeddedCommon/Views/img/icon_streaming.png"
	readonly property string control: "http://127.0.0.1:7071"

	onStreamStateChanged: console.info("emod: stream", streamState, reason)
	onOnChanged: {  // Each stream starts with no title
		titleRule = on ? TitleRule.create() : null
		seenTracks = []
	}

	// --- Now-playing titles. Property paths read from Engine on the unit; text as Engine's
	// TrackDisplayText shows it: the song name, or the file name when the "display file name" preference is on.
	property var titleRule: null
	property var seenTracks: []  // Per deck: the track last logged, so the journal shows what's read from each new one
	readonly property int deckCount: 2

	function translator(path) {
		var p = Planck.getProperty(path)
		return p ? p.translator : null
	}
	function field(path, name, fallback) {
		var t = translator(path)
		var v = t ? t[name] : undefined
		return v === undefined || v === null ? fallback : v
	}

	function sampleDeck(n) {
		var deck = "/Engine/Deck%1/".arg(n)
		var channel = "/Engine/Mixer/Channel%1/".arg(n)
		var loaded = field(deck + "Track/SongLoaded", "state", false)
		var file = loaded ? String(field(deck + "Track/FileName", "string", "")) : ""
		var song = loaded ? String(field(deck + "Track/SongName", "string", "")) : ""
		var artist = loaded ? String(field(deck + "Track/ArtistName", "string", "")) : ""
		var byFile = field("/Client/Preferences/Profile/Application/DisplayFileName", "state", false)
		return {
			playing: field(deck + "PlayState", "state", false),
			meterDb: Number(field(channel + "Meter/Volume", "unnormalized", -Infinity)),
			gainDb: Number(field(channel + "Crossfader/PostCrossfadeLevel", "unnormalized", -60)),
			filter: Number(field(channel + "SweepFx/Value", "value", 0.5)),
			artist: artist,
			title: byFile && file !== "" ? file : song,
			track: loaded ? file + "\n" + artist + "\n" + song : ""
		}
	}

	function postTitle(text) {
		console.info("emod: title", text)
		var xhr = new XMLHttpRequest()
		xhr.open("POST", control + "/title")
		xhr.setRequestHeader("Content-Type", "text/plain;charset=UTF-8")
		xhr.send(text)
	}

	Timer {
		interval: 1000
		repeat: true
		running: stream.titleRule !== null
		onTriggered: {
			var decks = []
			for (var n = 1; n <= stream.deckCount; n++) {
				var d = stream.sampleDeck(n)
				if (stream.seenTracks[n] !== d.track) {
					stream.seenTracks[n] = d.track
					console.info("emod: deck", n, JSON.stringify(d))
				}
				decks.push(d)
			}
			var text = TitleRule.update(stream.titleRule, Date.now(), decks)
			if (text !== null)
				stream.postTitle(text)
		}
	}

	function show(s, r) {
		reason = r
		streamState = s
	}

	function call(method, path) {
		var seen = posts
		var overlapped = posting  // A status asked during a start or stop can answer after it, with what it saw halfway
		var xhr = new XMLHttpRequest()
		xhr.onreadystatechange = function() {
			if (xhr.readyState !== XMLHttpRequest.DONE)
				return
			if (method === "POST")
				posting = false
			else if (seen !== posts || posting || overlapped)
				return
			if (xhr.status === 200) {
				var answer = JSON.parse(xhr.responseText)
				lost = false
				show(answer.state, answer.reason)
			} else if (method === "POST" || on || lost) {
				lost = true
				show("failed", "Stream control not reachable")
			}
		}
		xhr.open(method, control + path)
		xhr.send()
	}

	function toggle() {
		if (posting)
			return
		var path = on ? "/stop" : "/start"
		posting = true
		posts++
		if (!on)
			show("reconnecting", "Connecting")
		call("POST", path)
	}

	Timer {
		interval: 2000
		repeat: true
		running: stream.on || stream.lost
		onTriggered: stream.call("GET", "/status")
	}

	Component.onCompleted: {
		console.info("emod: stream UI loaded")
		call("GET", "/status")  // A stream outlives an Engine restart
		Qt.callLater(joinIndicators)
	}

	component StateIcon: ColoredImage {
		source: stream.iconUrl
		color: stream.stateColor
		visible: stream.streamState !== "off"
		width: 40
		height: 40
		fillMode: Image.PreserveAspectFit
	}

	// Joins the row Engine's record indicator sits in, so it lines up with it and shows where it does: the performance view only.
	// Engine builds that row anew each time the view opens and removes it on leaving, which takes the icon off screen with it.
	StateIcon {
		id: barIcon
		width: 32
		height: 32
		anchors.verticalCenter: parent ? parent.verticalCenter : undefined
	}

	function recordIndicator(item) {
		if (item.objectName === "StatusBar_RecordIndicator")
			return item
		for (var i = 0; i < item.children.length; i++) {
			var found = recordIndicator(item.children[i])
			if (found)
				return found
		}
		return null
	}

	function joinIndicators() {
		var found = recordIndicator(statusBar)
		barIcon.parent = found ? found.parent.parent : null  // Its Loader, then the row
	}

	Connections {
		target: statusBar
		function onStateChanged() { Qt.callLater(stream.joinIndicators) }
	}

	Switch {
		parent: recordingView
		z: 2
		x: 100
		height: 115
		background: null
		font: Style.fontH3
		text: "Stream"
		checkedExternally: stream.on
		onToggled: stream.toggle()
	}

	StateIcon {
		parent: recordingView
		z: 2
		x: 290
		y: 38
	}

	Text {
		parent: recordingView
		z: 2
		x: 100
		y: 118
		width: recordingView.width - 200
		horizontalAlignment: Text.AlignHCenter
		visible: stream.reason !== ""
		text: stream.reason
		color: stream.stateColor
		font: Style.fontH3
	}
}
