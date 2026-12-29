import SwiftUI

// BOTH the watch and iPhone app targets.

#if os(watchOS)
private let compact = true
#else
private let compact = false
#endif

// Open-Meteo asks for a credit.
private let source = "Weather data by Open-Meteo.com"

private func degrees(_ celsius: Double) -> String {
    Measurement(value: celsius, unit: UnitTemperature.celsius)
        .formatted(.measurement(width: .narrow, usage: .weather, numberFormatStyle: .number.precision(.fractionLength(0))))
}

private extension WeatherReport {
    var sky: LinearGradient {
        let grey = ["rain", "cloud", "snow", "fog", "bolt"].contains { symbol.contains($0) }
        let colors: [Color] = !isDay ? [Color(red: 0.04, green: 0.05, blue: 0.16), Color(red: 0.17, green: 0.22, blue: 0.42)]
            : grey ? [Color(red: 0.29, green: 0.36, blue: 0.45), Color(red: 0.50, green: 0.58, blue: 0.66)]
            : [Color(red: 0.13, green: 0.40, blue: 0.76), Color(red: 0.42, green: 0.67, blue: 0.91)]
        return LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
    }
    var zone: TimeZone { TimeZone(identifier: timeZoneID) ?? .current }
    func text(_ date: Date, _ style: Date.FormatStyle) -> String {
        var style = style
        style.timeZone = zone
        return date.formatted(style)
    }
}

private func icon(_ name: String) -> some View {
    Image(systemName: name).symbolVariant(.fill).symbolRenderingMode(.multicolor)
}

private struct Panel<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        content
            .padding(compact ? 8 : 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 16))
    }
}

/// Small card under a reply; tap for the full forecast.
struct WeatherCard: View {
    let report: WeatherReport
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            WeatherCardContent(report: report)
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showing) { WeatherDetail(report: report) }
    }
}

struct WeatherCardContent: View {
    let report: WeatherReport

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading) {
                    Text(report.place).font(.headline).lineLimit(1)
                    Text(degrees(report.temp)).font(.system(size: compact ? 34 : 48, weight: .thin))
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    icon(report.symbol).font(.title2)
                    Text(report.condition).font(.caption).lineLimit(2)
                }
            }
            Text(source).font(.caption2).opacity(0.8)
        }
        .foregroundStyle(.white)
        .padding(compact ? 10 : 16)
        .background(report.sky, in: RoundedRectangle(cornerRadius: 18))
    }
}

struct WeatherDetail: View {
    let report: WeatherReport
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(spacing: compact ? 8 : 12) {
                VStack(spacing: 2) {
                    Text(report.place).font(compact ? .headline : .largeTitle)
                    Text(degrees(report.temp)).font(.system(size: compact ? 52 : 96, weight: .thin))
                    Text(report.condition)
                    if let today = report.days.first {
                        Text("H:\(degrees(today.high))  L:\(degrees(today.low))")
                    }
                }
                .padding(.vertical, compact ? 4 : 24)

                Panel { hourly }
                Panel { daily }
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())]) {
                    tile("Feels like", "thermometer.medium", degrees(report.feels))
                    if let uv = report.uv { tile("UV index", "sun.max", "\(uv)") }
                    tile("Wind", "wind", "\(Int(report.windKmh.rounded())) km/h \(report.windDirection)")
                    tile("Humidity", "humidity", report.humidity.formatted(.percent.precision(.fractionLength(0))))
                    if let km = report.visibilityKm { tile("Visibility", "eye", "\(Int(km.rounded())) km") }
                    tile("Pressure", "gauge.medium", String(format: "%.1f kPa", report.pressureKPa))
                    tile("Dew point", "drop", degrees(report.dewPoint))
                    if let rise = report.sunrise { tile("Sunrise", "sunrise", report.text(rise, .init(date: .omitted, time: .shortened))) }
                    if let set = report.sunset { tile("Sunset", "sunset", report.text(set, .init(date: .omitted, time: .shortened))) }
                }
                Link(source, destination: URL(string: "https://open-meteo.com/")!).font(.caption2)
                if !compact { Button("Done") { dismiss() }.buttonStyle(.bordered) }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, compact ? 4 : 16)
        }
        .background(report.sky.ignoresSafeArea())
    }

    private var hourly: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: compact ? 12 : 20) {
                ForEach(report.hours, id: \.date) { hour in
                    VStack(spacing: 6) {
                        Text(report.text(hour.date, .init().hour())).font(.caption2)
                        icon(hour.symbol).frame(height: 20)
                        Text(degrees(hour.temp)).font(.callout.weight(.medium))
                    }
                }
            }
        }
    }

    private var daily: some View {
        let low = report.days.map(\.low).min() ?? 0
        let span = max((report.days.map(\.high).max() ?? 1) - low, 1)
        return VStack(spacing: 8) {
            ForEach(report.days, id: \.date) { day in
                HStack(spacing: compact ? 4 : 10) {
                    Text(report.text(day.date, .init().weekday(.abbreviated))).frame(width: compact ? 32 : 44, alignment: .leading)
                    icon(day.symbol).frame(width: 22)
                    Text(degrees(day.low)).opacity(0.7)
                    // The bar shows this day's range within the whole forecast's range.
                    GeometryReader { geo in
                        Capsule().fill(.black.opacity(0.2))
                        Capsule()
                            .fill(LinearGradient(colors: [.cyan, .yellow, .orange], startPoint: .leading, endPoint: .trailing))
                            .frame(width: geo.size.width * (day.high - day.low) / span)
                            .offset(x: geo.size.width * (day.low - low) / span)
                    }
                    .frame(height: 4)
                    Text(degrees(day.high))
                }
                .font(compact ? .caption2 : .body)
            }
        }
    }

    private func tile(_ title: String, _ symbol: String, _ value: String) -> some View {
        Panel {
            VStack(alignment: .leading, spacing: 4) {
                Label(title, systemImage: symbol).font(.caption2).opacity(0.7)
                Text(value).font(compact ? .callout : .title2).minimumScaleFactor(0.6).lineLimit(1)
            }
        }
    }
}
