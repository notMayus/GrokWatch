import Foundation

/// Cuándo nació GrokWatch y en qué versión va.
///
/// La fecha va escrita a mano a propósito. Las otras fechas que da el sistema no sirven para esto:
/// la de compilación cambia cada vez que se compila, y la de los archivos se pierde al copiarlos,
/// al restaurar un respaldo o al subirlos a GitHub. Esta se queda quieta.
///
/// Domingo 29 de noviembre de 2026, por la noche (hora de Bolivia): Keychain.swift, el primer
/// archivo escrito a mano, es de las 20:49, y el proyecto de Xcode se creó a las 21:13 — lo
/// confirman por separado el catálogo de recursos y los dos objetivos de pruebas, que Xcode
/// escribe al crear el proyecto y que llevan todos esa misma hora.
///
/// A GitHub se subió el 13 de diciembre de 2026 en un solo commit: 14 días después.
enum VersionGrok {
    /// Día en que se creó el proyecto.
    static let creada: Date = {
        var c = DateComponents()
        c.year = 2026; c.month = 11; c.day = 29
        return Calendar.current.date(from: c) ?? Date()
    }()

    /// Versión y compilación, tal como están en el proyecto de Xcode.
    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }
    static var compilacion: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }

    /// "GrokWatch 1.0 (1)"
    static var texto: String { "GrokWatch \(version) (\(compilacion))" }

    /// "29 de noviembre de 2026"
    static var creadaTexto: String {
        creada.formatted(.dateTime.day().month(.wide).year())
    }

    /// Cuánto tiempo lleva viva, en palabras: "23 días", "1 mes y 5 días", "1 año y 2 meses".
    static var edadTexto: String {
        let cal = Calendar.current
        let d = cal.dateComponents([.year, .month, .day], from: creada, to: Date())
        let (a, m, dd) = (d.year ?? 0, d.month ?? 0, d.day ?? 0)
        func plural(_ n: Int, _ uno: String, _ varios: String) -> String {
            "\(n) \(n == 1 ? uno : varios)"
        }
        if a > 0 {
            let años = plural(a, "año", "años")
            return m > 0 ? "\(años) y \(plural(m, "mes", "meses"))" : años
        }
        if m > 0 {
            let meses = plural(m, "mes", "meses")
            return dd > 0 ? "\(meses) y \(plural(dd, "día", "días"))" : meses
        }
        return plural(max(0, dd), "día", "días")
    }
}
