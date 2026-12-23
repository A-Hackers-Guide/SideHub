//
//  SideHubWidgetTemplates.swift
//  SideHub
//
//  Starting points for the Widgets tab. Each is plain JavaScript the user can edit.
//

import Foundation

struct SideHubWidgetTemplate: Identifiable {
    let id: String
    let name: String
    let symbol: String
    let blurb: String
    let script: String
}

enum SideHubWidgetTemplates {
    static let all: [SideHubWidgetTemplate] = [quickLaunch, playTime, clock, recent, signing, weather, hackerNews, blank]

    static let quickLaunch = SideHubWidgetTemplate(
        id: "quick", name: "Quick Launch", symbol: "play.circle.fill",
        blurb: "The app's icon and name. Tap to play.",
        script: """
        // Simple mode: return an object and SideHub lays it out for every size.
        // Keys: title, subtitle, value, footer, symbol, icon ("app"), progress (0–1),
        //       color, background (color or [gradient colors]), image (URL), refreshMinutes
        return {
          title: SideHub.app.name,
          subtitle: SideHub.app.jit ? "Tap to play with JIT ⚡" : "Tap to play",
          icon: "app",
          background: ["#1D2671", "#C33764"],
        }
        """)

    static let playTime = SideHubWidgetTemplate(
        id: "playtime", name: "Play Time", symbol: "hourglass",
        blurb: "Hours played and when you last played.",
        script: """
        const app = SideHub.app
        const mins = app.playMinutes
        const played = mins >= 60 ? (mins / 60).toFixed(1) + "h" : mins + "m"
        const last = app.lastPlayed ? new Date(app.lastPlayed) : null
        const ago = last ? Math.round((Date.now() - last) / 3600000) : null
        return {
          title: app.name,
          value: played,
          subtitle: last ? (ago < 1 ? "Played just now" : ago < 48 ? `Played ${ago}h ago` : `Played ${Math.round(ago / 24)}d ago`)
                         : "Not played yet",
          footer: "SideHub",
          icon: "app",
          progress: Math.min(1, mins / 600),   // bar fills at 10 hours
          background: ["#0F2027", "#2C5364"],
        }
        """)

    static let clock = SideHubWidgetTemplate(
        id: "clock", name: "Clock", symbol: "clock.fill",
        blurb: "Builder mode: a live clock and date.",
        script: """
        // Builder mode (like Scriptable): build the widget piece by piece.
        const w = new ListWidget()
        const g = new LinearGradient()
        g.colors = [new Color("#232526"), new Color("#414345")]
        w.backgroundGradient = g

        const top = w.addStack()
        top.layoutHorizontally()
        top.centerAlignContent()
        const icon = top.addAppIcon()
        icon.imageSize = new Size(28, 28)
        icon.cornerRadius = 7
        top.addSpacer()
        const day = top.addText(new Date().toLocaleDateString("en-US", { weekday: "long" }).toUpperCase())
        day.font = Font.boldSystemFont(11)
        day.textColor = new Color("#FF9F0A")

        w.addSpacer()
        const time = w.addDate(new Date())
        time.applyTimeStyle()
        time.font = Font.boldRoundedSystemFont(config.widgetFamily === "small" ? 34 : 44)
        time.textColor = Color.white()
        time.minimumScaleFactor = 0.5

        const date = w.addDate(new Date())
        date.applyDateStyle()
        date.font = Font.mediumSystemFont(13)
        date.textColor = new Color("#FFFFFF", 0.7)
        return w
        """)

    static let recent = SideHubWidgetTemplate(
        id: "recent", name: "Recently Played", symbol: "clock.arrow.circlepath",
        blurb: "Your last few games, best as Medium or Large.",
        script: """
        const apps = SideHub.apps
          .filter(a => a.lastPlayed)
          .sort((a, b) => b.lastPlayed - a.lastPlayed)
          .slice(0, config.widgetFamily === "large" ? 6 : 3)

        const w = new ListWidget()
        const g = new LinearGradient()
        g.colors = [new Color("#141E30"), new Color("#243B55")]
        w.backgroundGradient = g
        w.spacing = 8

        const title = w.addText("Recently Played")
        title.font = Font.boldRoundedSystemFont(15)
        title.textColor = Color.white()

        if (apps.length === 0) {
          const t = w.addText("Play something in SideHub!")
          t.textColor = new Color("#FFFFFF", 0.7)
        }
        for (const app of apps) {
          const row = w.addStack()
          row.layoutHorizontally()
          row.centerAlignContent()
          row.spacing = 10
          row.url = app.url                  // tapping a row launches that app
          const icon = row.addAppIcon(app.bundlePath)
          icon.imageSize = new Size(30, 30)
          icon.cornerRadius = 7
          const name = row.addText(app.name)
          name.font = Font.semiboldSystemFont(14)
          name.textColor = Color.white()
          name.lineLimit = 1
          row.addSpacer()
          const mins = row.addText(app.playMinutes >= 60 ? (app.playMinutes / 60).toFixed(1) + "h" : app.playMinutes + "m")
          mins.font = Font.monospacedSystemFont(12)
          mins.textColor = new Color("#FFFFFF", 0.6)
        }
        w.addSpacer()
        return w
        """)

    static let signing = SideHubWidgetTemplate(
        id: "signing", name: "Signing Countdown", symbol: "signature",
        blurb: "Days until your apps need re-signing.",
        script: """
        const until = SideHub.hub.signedUntil
        const days = until ? Math.max(0, (until - Date.now()) / 86400000) : null
        return {
          title: days === null ? "Not signed" : days < 1 ? "Expires today" : `${Math.floor(days)} days left`,
          subtitle: SideHub.hub.jitReady ? "JIT ready ⚡" : "JIT not connected",
          value: days === null ? "?" : String(Math.floor(days)),
          symbol: "signature",
          icon: "symbol",
          progress: days === null ? 0 : Math.min(1, days / 7),
          color: days !== null && days < 2 ? "#FFD60A" : "#FFFFFF",
          background: days !== null && days < 2 ? ["#8E2DE2", "#FF512F"] : ["#11998E", "#38EF7D"],
        }
        """)

    static let weather = SideHubWidgetTemplate(
        id: "weather", name: "Weather", symbol: "cloud.sun.fill",
        blurb: "Uses fetch() with the free Open-Meteo API.",
        script: """
        // Change these to your city's coordinates.
        const lat = 40.71, lon = -74.01, place = "New York"

        const data = await new Request(
          `https://api.open-meteo.com/v1/forecast?latitude=${lat}&longitude=${lon}` +
          `&current=temperature_2m,weather_code&daily=temperature_2m_max,temperature_2m_min` +
          `&temperature_unit=fahrenheit&timezone=auto`).loadJSON()

        const code = data.current.weather_code
        // WMO codes: 0 clear, 1–3 cloudy, 45–48 fog, 51–67 rain, 71–77 snow,
        //            80–82 rain showers, 85–86 snow showers, 95–99 thunderstorms
        const symbol = code === 0 ? "sun.max.fill" : code < 4 ? "cloud.sun.fill" : code < 50 ? "cloud.fog.fill"
                     : code < 70 ? "cloud.rain.fill" : code < 80 ? "cloud.snow.fill" : code <= 82 ? "cloud.heavyrain.fill"
                     : code <= 86 ? "cloud.snow.fill" : "cloud.bolt.rain.fill"
        return {
          title: place,
          value: Math.round(data.current.temperature_2m) + "°",
          subtitle: `H ${Math.round(data.daily.temperature_2m_max[0])}°  L ${Math.round(data.daily.temperature_2m_min[0])}°`,
          footer: "Tap to open " + SideHub.app.name,
          symbol: symbol,
          icon: "symbol",
          background: ["#2980B9", "#6DD5FA"],
          refreshMinutes: 30,
        }
        """)

    static let hackerNews = SideHubWidgetTemplate(
        id: "hn", name: "Top Story", symbol: "newspaper.fill",
        blurb: "Fetches the top Hacker News story.",
        script: """
        const ids = await (await fetch("https://hacker-news.firebaseio.com/v0/topstories.json")).json()
        const story = await (await fetch(`https://hacker-news.firebaseio.com/v0/item/${ids[0]}.json`)).json()
        console.log("Top story:", story.title)

        const w = new ListWidget()
        w.backgroundColor = new Color("#FF6600")
        const head = w.addStack()
        head.layoutHorizontally()
        head.centerAlignContent()
        head.spacing = 6
        const s = head.addSymbol("flame.fill")
        s.tintColor = Color.white()
        const label = head.addText("Top Story")
        label.font = Font.heavySystemFont(12)
        label.textColor = Color.white()
        w.addSpacer(6)
        const t = w.addText(story.title)
        t.font = Font.boldSystemFont(config.widgetFamily === "small" ? 14 : 17)
        t.textColor = Color.white()
        t.minimumScaleFactor = 0.6
        w.addSpacer()
        const meta = w.addText(`▲ ${story.score}  ·  ${story.descendants || 0} comments`)
        meta.font = Font.mediumSystemFont(11)
        meta.textColor = new Color("#FFFFFF", 0.8)
        w.refreshMinutes = 30
        return w
        """)

    static let blank = SideHubWidgetTemplate(
        id: "blank", name: "Blank", symbol: "curlybraces",
        blurb: "Start from scratch.",
        script: """
        // SideHub.app  – the app this widget opens: name, playMinutes, lastPlayed, jit, url…
        // SideHub.apps – every app in SideHub
        // SideHub.hub  – signedUntil, jitReady, appCount
        // config.widgetFamily – small, medium, large, accessoryCircular, accessoryRectangular, accessoryInline
        // await fetch(url) / new Request(url).loadJSON() for internet data
        //
        // Return an object (simple mode) or a ListWidget (builder mode).

        return { title: "Hello", subtitle: "Edit me!" }
        """)
}
