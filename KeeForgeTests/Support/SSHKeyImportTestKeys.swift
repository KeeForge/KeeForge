import Foundation

/// Throwaway SSH keys for the credential exchange import, as the Credential
/// Exchange Format carries them (unencrypted PKCS #8 DER). The ECDSA and RSA
/// keys come from `openssl genpkey`, the Ed25519 key from
/// `ssh-keygen`; each public key is what `ssh-keygen -y` prints for it, so
/// the expected values come from implementations independent of KeeForge.
/// They protect nothing.
enum SSHKeyImportTestKeys {
    struct Fixture {
        let pkcs8Base64: String
        /// Base64 SSH wire-format public key, as `ssh-keygen -y` prints it.
        let publicKeyBlob: String
        let fileName: String

        var pkcs8: Data { Data(base64Encoded: pkcs8Base64) ?? Data() }
        var publicKeyData: Data { Data(base64Encoded: publicKeyBlob) ?? Data() }
    }

    static let ed25519 = Fixture(
        pkcs8Base64: "MC4CAQAwBQYDK2VwBCIEIOp9Z73k4SC5kX2nooKzeqNzACWNAnkVlSWQJzj/ae+t",
        publicKeyBlob: "AAAAC3NzaC1lZDI1NTE5AAAAIM0eSCiFhhXLQBCOT2LTEv9GW4mSqK9jGS0kP12T9zu+",
        fileName: "id_ed25519"
    )

    static let p256 = Fixture(
        pkcs8Base64: """
        MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg9t6Nh8inTNBKm2Mqp9zd0oIUfg4T
        +LRN9SU+oeN0G3ChRANCAAT2diGFyTm0fIyg8Hhi5dfkg/VLRVKUzDYQd2AyvuvnJgYVq9+m8WrI
        Wloe0J26mErJhIpe5x1325M1fUHrWpXV
        """.replacingOccurrences(of: "\n", with: ""),
        publicKeyBlob: """
        AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBPZ2IYXJObR8jKDweGLl1+SD9UtFUpTMNhB3YD
        K+6+cmBhWr36bxashaWh7QnbqYSsmEil7nHXfbkzV9QetaldU=
        """.replacingOccurrences(of: "\n", with: ""),
        fileName: "id_ecdsa"
    )

    static let p384 = Fixture(
        pkcs8Base64: """
        MIG2AgEAMBAGByqGSM49AgEGBSuBBAAiBIGeMIGbAgEBBDAfSUat2wMFYoajkFYM99DBvdFasYds
        7P2VMtbtgv/E75OfWC/8dH6PKHo7ipEHY8uhZANiAASfRIu5uZItD+8/zJLXvna9kASDMqMM5sX7
        3biPBdFlKUudFBayweehjDkX/2pZgE3o/A1jAX4/wBpblLDc+xdd4DfO/CrcNE5CEl8upybClCdw
        kDl/oyDtdesCAcK7VsE=
        """.replacingOccurrences(of: "\n", with: ""),
        publicKeyBlob: """
        AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBJ9Ei7m5ki0P7z/Mkte+dr2QBIMyowzmxfvduI
        8F0WUpS50UFrLB56GMORf/almATej8DWMBfj/AGluUsNz7F13gN878Ktw0TkISXy6nJsKUJ3CQOX+jIO116wIBwrtW
        wQ==
        """.replacingOccurrences(of: "\n", with: ""),
        fileName: "id_ecdsa"
    )

    static let p521 = Fixture(
        pkcs8Base64: """
        MIHtAgEAMBAGByqGSM49AgEGBSuBBAAjBIHVMIHSAgEBBEGDBCH0rtlqI9VUF+nemEQGAyrvZSNs
        tOwzhZCIjua7YglFZS52ED9Wa0C+jGEOhtmy71Z0b1EYZGQfwIyqq8XPG6GBiQOBhgAEAQse87kB
        Kbqb2+BD1QElFtU9aMPEICZmktV2QyTQ2YFRZCZ4va1JhjQH0FpK/HfQeOfr1pW+xqLAWc9mcxXr
        tzkxAABGSOefpJ3528FL/B8jlKb2iJgYVNqjAsJ5/2o5pcBGsQBY2WtmPSSBkHWev72rUNyrhk2y
        lZ8UYWum4HeH2u+W
        """.replacingOccurrences(of: "\n", with: ""),
        publicKeyBlob: """
        AAAAE2VjZHNhLXNoYTItbmlzdHA1MjEAAAAIbmlzdHA1MjEAAACFBAELHvO5ASm6m9vgQ9UBJRbVPWjDxCAmZpLVdk
        Mk0NmBUWQmeL2tSYY0B9BaSvx30Hjn69aVvsaiwFnPZnMV67c5MQAARkjnn6Sd+dvBS/wfI5Sm9oiYGFTaowLCef9q
        OaXARrEAWNlrZj0kgZB1nr+9q1Dcq4ZNspWfFGFrpuB3h9rvlg==
        """.replacingOccurrences(of: "\n", with: ""),
        fileName: "id_ecdsa"
    )

    static let rsa2048 = Fixture(
        pkcs8Base64: """
        MIIEvgIBADANBgkqhkiG9w0BAQEFAASCBKgwggSkAgEAAoIBAQC7VLPYJ7naLaasMY/cVm2gfNbl
        D1QxjPN0L7D2RNoW5HT/31Q3dJ3GViAA3tq6MQwK9embNUZAxWpEjs1n4LMvXzi3KiO8A7DiJnKG
        99kIebGnK/0nAPKW10/mnU7q4QLR2ZssxxEqb159sTgfVo5y1AzN8LbdL2h2JHV+q980510tsqiu
        Vk1TelgKGvx9WLn/gQaEvO55r/qyVwpPpvD+ArZ++4ZRfgZVQyil4gblOyj6pbnM/tn1I0xkMdM1
        OG79UOumgEqynoMGf2QSdvKfIxpQLjNaMQ6hPt4av/kr1degPfIjIF1ZyMbspSFIOjV62h8b3+Kc
        hPKnhldg1WGfAgMBAAECggEAehLZW4uPthi3m1B00f3UVJflpcEWeW/DmjwV0nXNtMtNXwxWogix
        Y/TtyANxf5HEqkPT5luSG1VKScDRI9cujTk9CUdBoBy7oLOzQDa0zKwY07p7rnYUn61RmRN7wN2+
        a6elUkmq6v9GERxyWSGblEKQ0YcCcyKYrRxXIKO5wYvAomVDqkXkY+VHMTukDOmZY0OQOQRm3YGK
        qqPJe0wDkji8AzwlM6VlYAdH5p5orpplvOB5eCOVKo/RbZNLeqK0N9XkQE4paZbk9ZS8YFbuhNSm
        lxd7jHBZi5BOySMvW9hk6vA/YBgt0P8hYI2ej/ZssbJepGf0TLVA69dZ+aVmyQKBgQDyzRkJJdC8
        ce0B3s/wLqcJ5t88F3Vh2w1wslTxxP4rhqirwvPX/QUqtmXV7sLDRI+7mQITzDRlxUt22XfwysX7
        y/4tGQ/h02fZ3YeEvgOEGYNYalokBm1lMKk1D/rPLuXm58lfZhp46vzstsdKkZ69Q5f5dC9nVks1
        zV/ZEzkXXQKBgQDFg6lbodtAPx6gcRwzXoDVDt+ejo5otUqC4K9hG8j8VkFTbY6nG6kEKF7hChTz
        vbYycYdpvo8jWjkfSzfCVaVIZVjuEwtYzXfsfdT0pTFWzD4F9X9Cm/RlWcVkH190hwMhLT3x6Ine
        vj1RHzU/Vb0r+qxb0K/iRV77k4eMeUn5KwKBgCs1gsIU/7u5jpMpotm8g6+IbavVBOfAQvkOU32f
        MBhw422FyT1j4tqCEUdsMS7s8aNSDIOXcK+318Ez3Ft2ypsP55EBB8mJhM7J1MczxY5pt+0xKA+H
        MUqzyTkPOfRLBVD9aOHYWtewAgjiUj8cASLvd4lGOvVp7wKJJQiNmjhlAoGBAMUHcgpWi8CrNoIW
        U2tq+lmPXMNuseEB+DJWsJzOetA9uyzePU+16ASdwQf8Zqo+tWHcnph934wElLcC8byKczak4vGb
        TdZoIRlo7OafY3iShcyr+ScZK9Numdom8bHsfNK7ru+CaQYqAEDMQPHNNciJZyawJsQxL28G3FDl
        LUXBAoGBAJ15Xyix3Org3BQs6aaogoILZsZgmqaJyrVgpwJ45tilwODmdpOqDoJ73oU5HrsHnyIO
        rlKKQp7nJDyxzdqL9g3wKyzsC6PnabV24vokFirLhjcl+LXE9oQjgbCRBORzK79U2s1KQN1u1Qjn
        bMS9sIKGNslw3r7KDrfGLTrYXjP9
        """.replacingOccurrences(of: "\n", with: ""),
        publicKeyBlob: """
        AAAAB3NzaC1yc2EAAAADAQABAAABAQC7VLPYJ7naLaasMY/cVm2gfNblD1QxjPN0L7D2RNoW5HT/31Q3dJ3GViAA3t
        q6MQwK9embNUZAxWpEjs1n4LMvXzi3KiO8A7DiJnKG99kIebGnK/0nAPKW10/mnU7q4QLR2ZssxxEqb159sTgfVo5y
        1AzN8LbdL2h2JHV+q980510tsqiuVk1TelgKGvx9WLn/gQaEvO55r/qyVwpPpvD+ArZ++4ZRfgZVQyil4gblOyj6pb
        nM/tn1I0xkMdM1OG79UOumgEqynoMGf2QSdvKfIxpQLjNaMQ6hPt4av/kr1degPfIjIF1ZyMbspSFIOjV62h8b3+Kc
        hPKnhldg1WGf
        """.replacingOccurrences(of: "\n", with: ""),
        fileName: "id_rsa"
    )

    static let all = [ed25519, p256, p384, p521, rsa2048]

    /// `ed25519` as `ssh-keygen` itself writes it, with no comment.
    static let ed25519OpenSSHFile = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
        QyNTUxOQAAACDNHkgohYYVy0AQjk9i0xL/RluJkqivYxktJD9dk/c7vgAAAIjRQf930UH/
        dwAAAAtzc2gtZWQyNTUxOQAAACDNHkgohYYVy0AQjk9i0xL/RluJkqivYxktJD9dk/c7vg
        AAAEDqfWe95OEguZF9p6KCs3qjcwAljQJ5FZUlkCc4/2nvrc0eSCiFhhXLQBCOT2LTEv9G
        W4mSqK9jGS0kP12T9zu+AAAAAAECAwQF
        -----END OPENSSH PRIVATE KEY-----
        """
}
