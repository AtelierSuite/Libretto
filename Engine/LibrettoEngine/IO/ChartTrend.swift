import Foundation

struct ChartTrend {
    typealias Point = (x: Double, y: Double)

    static func samples(_ trend: XMLElement, points: [ChartSpec.Marker], domain: ClosedRange<Double>, curved: Bool) -> [Point] {
        func number(_ key: String) -> Double? {
            guard let value = trend.firstChild(named: key)?.attribute("val").flatMap(Double.init), value.isFinite else { return nil }
            return value
        }
        guard points.count >= 2, let kind = trend.firstChild(named: "trendlineType")?.attribute("val") else { return [] }
        if kind == "movingAvg" {
            let length = number("period") ?? 2
            guard (2...255).contains(length), let period = Int(exactly: length), period <= points.count else { return [] }
            var total = 0.0
            var result: [Point] = []
            for (i, point) in points.enumerated() {
                total += point.y / length
                if i >= period { total -= points[i - period].y / length }
                if i + 1 >= period { result.append((point.x, total)) }
            }
            return result
        }
        guard ["linear", "log", "power", "exp", "poly"].contains(kind) else { return [] }
        let logX = kind == "log" || kind == "power"
        let logY = kind == "exp" || kind == "power"
        let valid = points.filter { (!logX || $0.x > 0) && (!logY || $0.y > 0) }
        guard valid.count >= 2, let first = valid.map(\.x).min(), let last = valid.map(\.x).max(), first < last else { return [] }
        var start = max(domain.lowerBound, first - max(0, number("backward") ?? 0))
        let end = min(domain.upperBound, last + max(0, number("forward") ?? 0))
        if logX && start <= 0 { start = first }
        guard start < end else { return [] }
        let data: [Point] = valid.map { (logX ? log($0.x) : $0.x, logY ? log($0.y) : $0.y) }
        var intercept = logX ? nil : number("intercept")
        if logY, let fixed = intercept {
            guard fixed > 0 else { return [] }
            intercept = log(fixed)
        }
        let order = kind == "poly" ? number("order") ?? 2 : 1
        guard let degree = Int(exactly: order), (1...6).contains(degree),
              let fit = fit(data, degree: degree, intercept: intercept) else { return [] }
        let steps = kind == "linear" && !curved ? 1 : 96
        return (0...steps).map { index in
            let t = Double(index) / Double(steps)
            let x = start * (1 - t) + end * t
            let value = fit(logX ? log(x) : x)
            return (x, logY ? exp(value) : value)
        }
    }

    private static func fit(_ data: [Point], degree: Int, intercept: Double?) -> ((Double) -> Double)? {
        let count = Double(data.count)
        let center = intercept == nil ? data.reduce(0) { $0 + $1.x / count } : 0
        let scale = data.reduce(0) { max($0, abs($1.x - center)) }
        guard scale.isFinite, scale > 0 else { return nil }
        let first = intercept == nil ? 0 : 1
        guard data.count >= degree + 1 - first else { return nil }
        if degree == 1 {
            let mean = intercept ?? data.reduce(0) { $0 + $1.y / count }
            var covariance = 0.0, variance = 0.0
            for point in data {
                let t = (point.x - center) / scale
                covariance += t * (point.y - mean)
                variance += t * t
            }
            let slope = covariance / variance
            guard slope.isFinite else { return nil }
            return { mean + slope * (($0 - center) / scale) }
        }
        // Orthogonalize the scaled powers before solving the least-squares system.
        var basis: [[Double]] = []
        var matrix = Array(repeating: Array(repeating: 0.0, count: degree + 1), count: degree + 1)
        var coefficients = Array(repeating: 0.0, count: degree + 1)
        coefficients[0] = intercept ?? 0
        for power in first...degree {
            var column = data.map { pow(($0.x - center) / scale, Double(power)) }
            for (index, previous) in basis.enumerated() {
                var projection = 0.0
                for i in column.indices { projection += column[i] * previous[i] }
                matrix[first + index][power] = projection
                for i in column.indices { column[i] -= projection * previous[i] }
            }
            let length = sqrt(column.reduce(0) { $0 + $1 * $1 })
            guard length > 1e-12, length.isFinite else { return nil }
            matrix[power][power] = length
            for i in column.indices {
                column[i] /= length
                coefficients[power] += column[i] * (data[i].y - (intercept ?? 0))
            }
            basis.append(column)
        }
        for i in (first...degree).reversed() {
            for j in (i + 1)..<(degree + 1) { coefficients[i] -= matrix[i][j] * coefficients[j] }
            coefficients[i] /= matrix[i][i]
        }
        return { x in
            let t = (x - center) / scale
            return coefficients.reversed().reduce(0) { $0 * t + $1 }
        }
    }
}
