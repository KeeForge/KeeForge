import Foundation

/// A preset a blank New Entry form can start from. Its fields are ordinary string fields with
/// English names, taken from the layout convention drafted in keepassxc#8228 where it has one,
/// so other KeePass apps show them as custom fields. Nothing records which template an entry
/// came from: once saved it is an ordinary entry.
enum EntryTemplate: String, CaseIterable, Identifiable, Sendable {
    case login
    case creditCard
    case bankAccount
    case identityDocument
    case secureNote

    struct Field: Equatable, Sendable {
        let key: String
        let isProtected: Bool
    }

    static let cardNumberKey = "CardNumber"

    var id: Self { self }

    var displayName: String {
        switch self {
        case .login: String(localized: "Login")
        case .creditCard: String(localized: "Credit Card")
        case .bankAccount: String(localized: "Bank Account")
        case .identityDocument: String(localized: "Identity Document")
        case .secureNote: String(localized: "Secure Note")
        }
    }

    var fields: [Field] {
        switch self {
        case .login, .secureNote:
            []
        case .creditCard:
            [
                Field(key: Self.cardNumberKey, isProtected: true),
                Field(key: "CardHolderName", isProtected: false),
                Field(key: "Expiry", isProtected: false),
                Field(key: "CVV", isProtected: true),
                Field(key: "PIN", isProtected: true),
            ]
        case .bankAccount:
            [
                Field(key: "AccountHolderName", isProtected: false),
                Field(key: "BankName", isProtected: false),
                Field(key: "AccountNumber", isProtected: true),
                Field(key: "IBAN", isProtected: true),
                Field(key: "BIC", isProtected: false),
                Field(key: "PIN", isProtected: true),
            ]
        case .identityDocument:
            [
                Field(key: "Name", isProtected: false),
                Field(key: "DocumentNumber", isProtected: true),
                Field(key: "IssuingAuthority", isProtected: false),
                Field(key: "IssueDate", isProtected: false),
                Field(key: "Expiry", isProtected: false),
            ]
        }
    }

    /// Whether the form leaves out username, password, websites and the verification code.
    var hidesLoginFields: Bool { self != .login }
}
