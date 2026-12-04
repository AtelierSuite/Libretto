import LibrettoEngine
import UIKit

/// The bar above the keyboard in the code editor: a Tab key, completions
/// for the word being typed, and the symbols the language uses most.
final class CodeSuggestionBar: UIInputView {
    var onTab: (() -> Void)?
    var onSymbol: ((String) -> Void)?
    var onCompletion: ((CodeCompletion) -> Void)?

    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let completionStack = UIStackView()
    private let divider = UIView()
    private var completions: [CodeCompletion] = []

    init(symbols: [String]) {
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 48), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.spacing = 6
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        completionStack.axis = .horizontal
        completionStack.spacing = 6
        divider.backgroundColor = .separator
        divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
        divider.heightAnchor.constraint(equalToConstant: 24).isActive = true

        let tab = button(image: "arrow.right.to.line", label: String(localized: "CodeEditor.InsertTab"))
        tab.addAction(UIAction { [weak self] _ in self?.onTab?() }, for: .primaryActionTriggered)
        stack.addArrangedSubview(tab)
        stack.addArrangedSubview(completionStack)
        stack.addArrangedSubview(divider)
        for symbol in symbols {
            let key = button(title: symbol, style: .gray())
            key.addAction(UIAction { [weak self] _ in self?.onSymbol?(symbol) }, for: .primaryActionTriggered)
            stack.addArrangedSubview(key)
        }
        scroll.addSubview(stack)
        addSubview(scroll)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 48),
            scroll.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerYAnchor),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
        completionStack.isHidden = true
        divider.isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Shows the completions for the word being typed, before the symbols.
    func show(_ completions: [CodeCompletion]) {
        guard completions != self.completions else { return }
        self.completions = completions
        completionStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for completion in completions {
            let chip = button(
                title: completion.label,
                image: completion.kind == .snippet ? "curlybraces" : nil,
                style: completion.kind == .word ? .gray() : .tinted()
            )
            chip.accessibilityHint = completion.kind == .snippet ? completion.preview : nil
            chip.addAction(UIAction { [weak self] _ in self?.onCompletion?(completion) }, for: .primaryActionTriggered)
            completionStack.addArrangedSubview(chip)
        }
        completionStack.isHidden = completions.isEmpty
        divider.isHidden = completions.isEmpty
        scroll.setContentOffset(CGPoint(x: -scroll.adjustedContentInset.left, y: 0), animated: false)
    }

    private func button(
        title: String? = nil, image: String? = nil, label: String? = nil, style: UIButton.Configuration = .plain()
    ) -> UIButton {
        var configuration = style
        configuration.cornerStyle = .capsule
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
        configuration.imagePadding = 4
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
        if let image { configuration.image = UIImage(systemName: image) }
        if let title {
            configuration.attributedTitle = AttributedString(title, attributes: AttributeContainer([
                .font: UIFont.monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .regular),
            ]))
        }
        let button = UIButton(configuration: configuration)
        button.accessibilityLabel = label ?? title
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
        return button
    }
}
