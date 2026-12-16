import UIKit

/// Клавиатура прячется касанием в любом месте экрана вне поля ввода.
/// Касание при этом доходит и до кнопок: распознаватель ничего не перехватывает.
final class KeyboardDismiss: NSObject, UIGestureRecognizerDelegate {
    static let shared = KeyboardDismiss()
    private static let name = "pulse.dismissKeyboard"

    /// Поставить распознаватель на окно приложения (один раз).
    static func install() {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        for window in windows where !(window.gestureRecognizers ?? []).contains(where: { $0.name == name }) {
            let tap = UITapGestureRecognizer(target: shared, action: #selector(tapped))
            tap.name = name
            tap.cancelsTouchesInView = false
            tap.delegate = shared
            window.addGestureRecognizer(tap)
        }
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        recognizer.view?.endEditing(true)
    }

    // Касание самого поля ввода не должно тут же прятать клавиатуру.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var view = touch.view
        while let current = view {
            if current is UITextField || current is UITextView || current is UISearchBar { return false }
            view = current.superview
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
