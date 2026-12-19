import StoreKit
import SwiftUI

/// Optional tips ("buy me a coffee"). Each is a consumable In-App Purchase: it unlocks nothing,
/// can be bought any number of times, and Apple handles payment and receipts.
@MainActor
@Observable
final class TipJar {
    static let shared = TipJar()

    /// Product IDs as created in App Store Connect, cheapest first.
    static let productIDs = [
        "com.warhound.orbit.tip.coffee",   // 2.99
        "com.warhound.orbit.tip.lunch",    // 9.99
        "com.warhound.orbit.tip.dinner",   // 19.99
        "com.warhound.orbit.tip.patron",   // 99.99
    ]
    private static let countKey = "tipCount"

    private(set) var products: [Product] = []
    private(set) var isLoading = false
    private(set) var purchasing: String?
    private(set) var loadFailed = false
    /// Set after a successful tip, to show the thank-you.
    var justThanked = false
    private(set) var tipCount = UserDefaults.standard.integer(forKey: TipJar.countKey)
    private var updates: Task<Void, Never>?

    /// Finishes any tip that completed while the app wasn't open (Ask to Buy, interrupted payment).
    func start() {
        guard updates == nil else { return }
        updates = Task {
            for await result in Transaction.updates {
                if case .verified(let transaction) = result {
                    await transaction.finish()
                }
            }
        }
    }

    func load() async {
        guard products.isEmpty, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let found = try await Product.products(for: Self.productIDs)
            products = found.sorted { $0.price < $1.price }
            loadFailed = products.isEmpty
        } catch {
            loadFailed = true
        }
    }

    func buy(_ product: Product) async {
        purchasing = product.id
        defer { purchasing = nil }
        guard let result = try? await product.purchase() else { return }
        switch result {
        case .success(.verified(let transaction)):
            await transaction.finish()
            tipCount += 1
            UserDefaults.standard.set(tipCount, forKey: Self.countKey)
            justThanked = true
        case .success(.unverified(let transaction, _)):
            await transaction.finish()
        case .pending, .userCancelled:
            break
        @unknown default:
            break
        }
    }

    /// Friendly name and line for each tip, matched by product ID.
    static func label(for id: String) -> (title: String, detail: String, icon: String) {
        switch id {
        case "com.warhound.orbit.tip.coffee": ("Coffee", "Buy the developer a coffee", "cup.and.saucer")
        case "com.warhound.orbit.tip.lunch": ("Lunch", "Buy the developer lunch", "takeoutbag.and.cup.and.straw")
        case "com.warhound.orbit.tip.dinner": ("Dinner", "Treat the developer to dinner", "fork.knife")
        default: ("Patron", "Backs Orbit for the long haul", "star")
        }
    }
}

/// The tips on their own screen: used for demo screenshots (`-demo -demoTips YES`), which
/// App Review asks for with each tip.
struct TipJarScreen: View {
    var body: some View {
        NavigationStack {
            List { TipJarSection() }
                .navigationTitle("Support Orbit")
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// Settings section: four tip buttons with prices from the App Store, in the person's currency.
struct TipJarSection: View {
    @State private var tips = TipJar.shared

    /// Sample rows for demo screenshots, where the App Store isn't reachable.
    private static let demoRows: [(id: String, price: String)] = [
        ("com.warhound.orbit.tip.coffee", "£2.99"),
        ("com.warhound.orbit.tip.lunch", "£9.99"),
        ("com.warhound.orbit.tip.dinner", "£19.99"),
        ("com.warhound.orbit.tip.patron", "£99.99"),
    ]

    @ViewBuilder
    private func tipRow(id: String, price: String, busy: Bool) -> some View {
        let label = TipJar.label(for: id)
        HStack(spacing: 12) {
            Image(systemName: label.icon)
                .frame(width: 28)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(label.title).foregroundStyle(.primary)
                // An explicit grey: plain .secondary inside a Button picks up the tint colour.
                Text(label.detail).font(.caption).foregroundStyle(Color(uiColor: .secondaryLabel))
            }
            Spacer()
            if busy {
                ProgressView()
            } else {
                Text(price)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.tint)
            }
        }
    }

    var body: some View {
        Section {
            if DemoData.isActive {
                ForEach(Self.demoRows, id: \.id) { row in
                    Button {} label: { tipRow(id: row.id, price: row.price, busy: false) }
                }
            } else if tips.products.isEmpty {
                if tips.loadFailed {
                    Text("Tips aren't available right now.")
                        .foregroundStyle(.secondary)
                } else {
                    HStack { Text("Loading…").foregroundStyle(.secondary); Spacer(); ProgressView() }
                }
            }
            ForEach(tips.products, id: \.id) { product in
                let label = TipJar.label(for: product.id)
                Button {
                    Task { await tips.buy(product) }
                } label: {
                    tipRow(id: product.id, price: product.displayPrice, busy: tips.purchasing == product.id)
                }
                .disabled(tips.purchasing != nil)
                .accessibilityLabel("Tip \(label.title), \(product.displayPrice)")
            }
        } header: {
            Text("Support Orbit")
        } footer: {
            Text(tips.tipCount > 0
                 ? "Thank you for supporting Orbit. All features are included for free. Tips are optional and unlock no features."
                 : "Orbit has no ads or tracking. All features are included for free. Tips are optional and unlock no features.")
        }
        .task { if !DemoData.isActive { await tips.load() } }
        .alert("Thank you!", isPresented: $tips.justThanked) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Your support keeps Orbit going.")
        }
    }
}
