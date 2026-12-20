import Foundation

nonisolated enum PetSky: Equatable, Sendable {
    case none, rain, sun

    init(code: Int, day: Bool) {
        switch code {
        case 0, 1: self = day ? .sun : .none
        case 51, 53, 55, 56, 57, 61, 63, 65, 66, 67, 80, 81, 82, 95, 96, 99: self = .rain
        default: self = .none
        }
    }
}

/// Only city centres rounded to tenths of a degree are retained and sent to the forecast service.
nonisolated struct PetWeatherPlace: Equatable, Codable, Sendable, Identifiable {
    let name: String
    let latitudeTenths: Int
    let longitudeTenths: Int
    var id: String { "\(latitudeTenths),\(longitudeTenths)" }

    init?(name: String, latitude: Double, longitude: Double) {
        let text = String(name.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(60))
        guard !text.isEmpty, (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        self.name = text
        latitudeTenths = Int((latitude * 10).rounded())
        longitudeTenths = Int((longitude * 10).rounded())
    }

    var valid: Bool {
        !name.isEmpty && (-900...900).contains(latitudeTenths) && (-1800...1800).contains(longitudeTenths)
    }
}

nonisolated enum PetWeather {
    private struct Places: Decodable {
        struct City: Decodable {
            let name: String
            let latitude, longitude: Double
            let admin1, country: String?
        }
        let results: [City]?
    }
    private struct Forecast: Decodable {
        struct Current: Decodable {
            let weather_code, is_day: Int
        }
        let current: Current
    }

    private static let session: URLSession = {
        let options = URLSessionConfiguration.ephemeral
        options.urlCache = nil
        options.httpCookieStorage = nil
        options.urlCredentialStorage = nil
        options.timeoutIntervalForRequest = 12
        options.timeoutIntervalForResource = 20
        return URLSession(configuration: options)
    }()

    private static func request(_ components: URLComponents) async throws -> Data {
        guard let url = components.url else { throw URLError(.badURL) }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              data.count <= 512 * 1024 else { throw URLError(.badServerResponse) }
        return data
    }

    static func cities(for query: String) async throws -> [PetWeatherPlace] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...64).contains(text.count), var url = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")
        else { throw URLError(.badURL) }
        url.queryItems = [URLQueryItem(name: "name", value: text), .init(name: "count", value: "8"),
                          .init(name: "language", value: "zh")]
        return try parseCities(await request(url))
    }

    static func parseCities(_ data: Data) throws -> [PetWeatherPlace] {
        let items = try JSONDecoder().decode(Places.self, from: data).results ?? []
        var accepted = Set<String>()
        return items.compactMap { item in
            let name = [item.name, item.admin1 == item.name ? nil : item.admin1, item.country]
                .compactMap { $0 }.joined(separator: " · ")
            guard let place = PetWeatherPlace(name: name, latitude: item.latitude, longitude: item.longitude),
                  accepted.insert(place.id).inserted else { return nil }
            return place
        }
    }

    static func forecastRequest(_ place: PetWeatherPlace) throws -> URLComponents {
        guard place.valid, var url = URLComponents(string: "https://api.open-meteo.com/v1/forecast")
        else { throw URLError(.badURL) }
        url.queryItems = [URLQueryItem(name: "latitude", value: String(Double(place.latitudeTenths) / 10)),
                          .init(name: "longitude", value: String(Double(place.longitudeTenths) / 10)),
                          .init(name: "current", value: "weather_code,is_day")]
        return url
    }

    static func current(at place: PetWeatherPlace) async throws -> PetSky {
        let data = try await request(forecastRequest(place))
        let weather = try JSONDecoder().decode(Forecast.self, from: data).current
        return PetSky(code: weather.weather_code, day: weather.is_day == 1)
    }
}
