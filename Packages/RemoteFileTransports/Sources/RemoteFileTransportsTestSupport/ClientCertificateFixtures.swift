import Foundation

/// Throwaway PKCS#12 files for client-certificate tests, issued by a discarded test CA
/// (openssl, P-256). They open nothing outside these tests; the passphrase is `test`.
public enum ClientCertificateFixtures {
    public static let passphrase = "test"

    /// "KeeForge Test Client", valid until 2126, encoded the way OpenSSL 3 does by default (PBES2, AES-256, SHA-256).
    public static let client = decode("""
        MIIDzAIBAzCCA4IGCSqGSIb3DQEHAaCCA3MEggNvMIIDazCCAhoGCSqGSIb3DQEHBqCCAgswggIHAgEAMIICAAYJKoZIhvcNAQcB
        MF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBDEvKWD/gyA/0eoEqtYsiSwAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFl
        AwQBKgQQcbL3CR+sNmUfnOq14axE3YCCAZCyGjokcUsAk5mTGaCgpjZlWjoLCcRyEPqTPtHklrKdn4YFeiasDNDNm10pvbGeE26J
        /o7GlfkNiikY+brprvXfHwGOKtqyjvdtU/P8LxapczspuwWmqxFDxf4Q8pJRCRaAvIy28Nb1kJjcWTWw6D4HPMYlQasAq7dj7n/y
        QpblHX6OXFBmyCrNWrMWbqa4+FUALFWmYcD0ZOk6EycoiCr7MHl9JZf5R5EiXZJlA2jaelhKjoSJYgKBL8ip/cjqhGA7li9YnIvx
        RTt4Lqcm9tftp+aM3ugOFUWq0oaiXOst+jJuKEDR2qT74YBWXb/azydhM5WyN2FuZ+mJieLCgk0Zm2DkiAlj4QJ/xhaXcBO8ZIQt
        vRPspURVLgVwQNkc+0KeyO6s8VBUF9TW1oku9Rerb6Zch12V2jUcbBWao2AUS7mJ2aD0SJuZvtjNS6cxZwWeV5HmKkuNPZc9gIbS
        w8nqW8Oi6ZOBprsVV86zrn2RK+kPRr00IwxUTV/0EQYBCXNTlkAzVYlb/6CuSbOSwsWxMIIBSQYJKoZIhvcNAQcBoIIBOgSCATYw
        ggEyMIIBLgYLKoZIhvcNAQwKAQKggfcwgfQwXwYJKoZIhvcNAQUNMFIwMQYJKoZIhvcNAQUMMCQEEG5TXzW7MmxBu8trcPk57YwC
        AggAMAwGCCqGSIb3DQIJBQAwHQYJYIZIAWUDBAEqBBDhvCVdQ++eRNhj3fcDMnd6BIGQSNt6Jtd7qqUzJEn0z0I1PWMT+rN61AWj
        6B/dFASSwK2Gnfv9mvqWkhqTH5BkSsEw0m60UjLWTVYp456zqP7Si2TjWri0Zc088MdMKBUxypWBMps0POCr+68WJHXYHUrMfCzV
        06nFCKqiVV1Qz+EWHMsM6+umJlSzMcJUamEgfELrVwp1LSfwN+aCGnRQCanXMSUwIwYJKoZIhvcNAQkVMRYEFDOjBT+AC8ITnG4S
        xTIiDcCTjXlfMEEwMTANBglghkgBZQMEAgEFAAQgf/uI1HBPTSAE1LrrEwu2u+n89YvKabn3W3R2VGphYFQECL1QRSJFkACBAgII
        AA==
        """)

    /// The same certificate with its CA, in the older 3DES and RC2 format.
    public static let clientWithChain = decode("""
        MIIEggIBAzCCBEgGCSqGSIb3DQEHAaCCBDkEggQ1MIIEMTCCAycGCSqGSIb3DQEHBqCCAxgwggMUAgEAMIIDDQYJKoZIhvcNAQcB
        MBwGCiqGSIb3DQEMAQYwDgQIXpUjYjIub7gCAggAgIIC4I8T7ynvvSJOEP4kADTdwYi//pi3O+mdiaNEhQu2P8JImsQ+aIgnq6l+
        ors4Fapz58Pfr+NkRyEkc11vmLRDF0memkNRRQX7/uuFTyShAo0+cgCW+UIDB3Zw5fSWCmmsEtXxOkLLY1cN8wOgXKKxfXOowpph
        TMr3qMOByRLR5ANeDRq3zKdFTd1/Grbzf/9GjGFDMX3Kg1QJHnirNbYkVm+4gUF/9BoQ9tHsGJvpH5Pv3tie6Ye6uTxktAFVtpji
        DUIp10qhAk71cxixR8ZwCE4Z9y5malGgQvD+813TJTx8AKPT2owk3uOC0UVvHTuDBlHw/07W4FtZDHHnkKoDiyzUM6SFE4sQMesS
        ljWDcOVBSQhri/+pilBlQ01cBQalPR/ZMI94ljCV8CRSckRAGc+DbBCA3H1OzR111r2oB4nOAPe38PgbCEZ+fwDKeou6D5wvMl51
        y8NmsX5OB0NSQdnDIBcujylH35zC0TXEkSzC/bkCLq8iuc+lx9/SSzi8wRSj0ztCpfY/37tDDVrvrM/qB24m5dT89Nc8oE5sWUnQ
        uXhVUC6KzzzUEQ7ZxsSaodJzowVeVWh3s4bfQ8tFvwYpJgB2UbRf1g+m+hXNIEMBVCwv4hmQXPpcvBG9ams3rPkFi5gi7/ZWQYI0
        yr5ElEGJE2Jc9FCREJO8e+g+rDUlZxg8UqHMMw7HU2UOt0tQ9tI6uvo//hEQ3FxxomLAu4ErsXwwa7gGb5A1U5RxSgiZtSKu/Dih
        Q1hHU66uCHl9PIc7UtqxDBws2pm0rf1gqZWTcv/EbIPCf2QUeqfuQBjLh2KH1HoibqeSZaqViXWTkU6eQh5dP3hN2SnOl+oapVO5
        hnfA8yA1mvqwEz3lM1uQT6YQYDErF56knY2DtBhc7L9JFtY39+po3PehS7WokSPeS+o+s+JbUTyf4KGgTNKlRzGDT3DS3SeGBN8e
        b0YDVSnIvUNqYtrYSQPVYFqy9rowggECBgkqhkiG9w0BBwGggfQEgfEwge4wgesGCyqGSIb3DQEMCgECoIG0MIGxMBwGCiqGSIb3
        DQEMAQMwDgQIDrFcNg2UY/0CAggABIGQ1xpbmp3GjGiTryI+HweKPGkYk6kckiwZEgdVG61V/FVz4VABkNrKldC9bOyUI84LeD8w
        /187snMB0/yguxhRmyLmRLuITOrpUsQBBqLVfWARP5KNLW1234wV1Sx+rexGOhdpu+Qj9X8JYH1RVDRrIj1Q24qyfeAXGSJzfW/x
        9vnUCE8zL3qiq7HEJl/umYmwMSUwIwYJKoZIhvcNAQkVMRYEFDOjBT+AC8ITnG4SxTIiDcCTjXlfMDEwITAJBgUrDgMCGgUABBT4
        QZVb/rp2O7XxMsCPwPg92wK9zQQILFzNy9g/bt0CAggA
        """)

    /// "KeeForge Expired Client", expired on 1 January 2021.
    public static let expired = decode("""
        MIIDzAIBAzCCA4IGCSqGSIb3DQEHAaCCA3MEggNvMIIDazCCAhoGCSqGSIb3DQEHBqCCAgswggIHAgEAMIICAAYJKoZIhvcNAQcB
        MF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBDUN21yPqd/rV0ADsrZbhqAAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFl
        AwQBKgQQuPexLgnpViJgXb0L6XOQvoCCAZDd8joicsUzy1FnCrS0aLe9m8ZUtUd/BrQUtvs3idUBN19Q+wzShUtc4KTfrY/kqIfB
        SFhU3FJAK7EV8rWudDMRQ1lUkjB9ATyBvH/a0jTb86+AyDzNcsavlo2ezYkFb+6bExeSFua/wfR+PeNUsjvtA/Hi6RePJQrrdKD1
        VtUPaxUldK5P4JFcqPLNJ0CNCR04FUCsOuMwf/GpbtA0Nwy50OSWvSpnq+uep5HhOjVdN6qvp5GKmhkZYyAPOXTbZKamHSA3GlQW
        c0wtm3S062POTOOGk8Y0xBwKTeumdDLzNrUfpNhDwuunSrYH4yZcdy/1xS+aXOy70alIjsaxhpTwCPYEGEv+1I39gPG6NR9gXgZR
        ZE7Uo08SypWhSVUp4+4FIrWsGxDYdfhupZBcO39MsY6RAbt1rzmcCVpaRvQ1yHjHq2J3Grc8lEpuEyprhV8IOg/0ax2M1K5QG1uq
        NeJ2tbE3kLK0q16ieU64DnMgDAU5ywdFTQyH0W+DTywREhob42zsXV5AFEwFO9/RBLhcMIIBSQYJKoZIhvcNAQcBoIIBOgSCATYw
        ggEyMIIBLgYLKoZIhvcNAQwKAQKggfcwgfQwXwYJKoZIhvcNAQUNMFIwMQYJKoZIhvcNAQUMMCQEEC057xAA7XBcVAnHbQ7V9JMC
        AggAMAwGCCqGSIb3DQIJBQAwHQYJYIZIAWUDBAEqBBDzfhwPFh7P1QnsIrBVjK/HBIGQIaFhfgcalbOU09EjjK1KfgdULKV+E85J
        pAvsgEjf06xJA5c07BDneUR+hzObBt9+GRL+uPb/e/X17Shzta6xSTHJVLABoQJjrtqIpe1xQoN0jg9AA4ER8LUkcKEQv+5Ay2Sx
        QERK5ucsRjltXoeDreGDtKqA7Gx53EPGbf/D8T05BL2/0srL91ovrW09aZYVMSUwIwYJKoZIhvcNAQkVMRYEFExWRcn4povSwCqW
        P/OkBz+x+FyiMEEwMTANBglghkgBZQMEAgEFAAQgzq+OkygaU2jtDkWfr+UR0a4l9dKQfs6NehHvHhy/dpUECGhHB0K+qsKmAgII
        AA==
        """)

    /// A certificate without a private key.
    public static let certificateOnly = decode("""
        MIIB/AIBAzCCAcIGCSqGSIb3DQEHAaCCAbMEggGvMIIBqzCCAacGCSqGSIb3DQEHBqCCAZgwggGUAgEAMIIBjQYJKoZIhvcNAQcB
        MBwGCiqGSIb3DQEMAQYwDgQI8aeeiSadAoUCAggAgIIBYM2eCVVMRS4W6OoUYPnggdiQ1439gRrF8jw40SzNC/yFbch3vaXP7jvw
        C/txWPK0fiGQf6LKGL2HyTjYhiRzKpYV2Q+Ils+pXSCJ/nn1jW8TE1M7wvmgFOBo8j5R4/lifohRSLJCdNg50MkfMOmgwR84ICT+
        xhb4T2LjD7jc3QtBabTVzZZh8EebJhT8AtLS+sIgq5dU0zTJzAt83ipk3FET81u/KGjNcQNQtMztHmFHYLtCxxn27eeLXAEByDYp
        X4f/JX7NXMQKVDU29yQWIcgcFQk/jvvDPsAwMu/rFdVVTgbjJMbDmSgVcZJ/+fmJLricJWmhiRP0lmgzfwNbDFMQ3JdvzhV81Z/4
        fzj4UE1azqEJFiChgluc4VdDOnvU2kzFNdlV/MpJqvO2X5i+u12mR8QZbK/6cniIqtQgVqUDPTmBQ/Ehlm8R3cxTZqVpSa8ciLrh
        zg+BDWsnlxBNeSQwMTAhMAkGBSsOAwIaBQAEFKDxXEBLXxIUwiw0WXRKj6/9H7zkBAjTr4vv9+XD6AICCAA=
        """)

    /// "localhost", for a loopback TLS server.
    public static let server = decode("""
        MIIDvAIBAzCCA3IGCSqGSIb3DQEHAaCCA2MEggNfMIIDWzCCAgoGCSqGSIb3DQEHBqCCAfswggH3AgEAMIIB8AYJKoZIhvcNAQcB
        MF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBAK8poOT8a46B/WpXRwkKoJAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFl
        AwQBKgQQzeJBbKr3hr9cYjUQaGnqoYCCAYAa0dgqsb2Ku1+kfmMUYadMSLqTqCmcP0wTFtWYHrOMcSnMNeb7lR2Noh7OY+WX8PzV
        VzyOwCwajJDl1lVfgyTjRZEw+SCSPhlMyZfqRTx3WT+OkmoBwHHupERqlN0qTGiNiI8rQD8BvpXwIUi/1cB6WEJfWhhc4+Pp9CQj
        cUtWm01z2QrW4Rq5KZZDrhXvhpjMTZ0EAot4KR8ECYB/j0qHj73vd6Pfcj32/CfUKirAdZ5FAByC/Vn+G9mdHUNbLIm4mHu3SeiM
        ge0/ePv9MwbeBwEWKGXSWWNwvP9UYkZJVxrAsW6ahF92ktwIX+psKtZysHjeTZC6ZW88qAA5bjNcR7FAV7caR/MBXwBBjynbEvXy
        v9AyBtVCl1cI0X5Rpn8zAZalUnc4d2vgqdx/yQ6WFuU93MVLL8OwIge0fq/FWb7oK5bUPxTSKpHWTjKJAxV0ADoMaA8CXDWvkffQ
        cpXcccWIIrILT+dZcivKy1xsKMnwCUxKY0S2mWUteDZRA+AwggFJBgkqhkiG9w0BBwGgggE6BIIBNjCCATIwggEuBgsqhkiG9w0B
        DAoBAqCB9zCB9DBfBgkqhkiG9w0BBQ0wUjAxBgkqhkiG9w0BBQwwJAQQZLQd4wmkja0JEpMGRpIBHwICCAAwDAYIKoZIhvcNAgkF
        ADAdBglghkgBZQMEASoEED6bPgWTZ2FPfDJ3rQ/flmoEgZCfIQwaSgCsX5zQd06JJAY+a3P2iFg1o9dspSzMdbC3LdCK2a1fxz+J
        zv28E2UWgrQTdPSUewC/sNG4D5FN2rJixoZgOfrOSYFDCmdVr8uYV9oc6pWpkxeNCouYLRB37btNFJ25R7jZDFTtFc38//oVdKvx
        WAMvrvItQaX5KEkZ3BF/qfaABRv3CDP3guQJQqcxJTAjBgkqhkiG9w0BCRUxFgQUXIZdVSPgEzZIyqTzJ4JE9UQFJnQwQTAxMA0G
        CWCGSAFlAwQCAQUABCBg0DW/Ca7/WQNEc9XdCL31xg5gZyfMe1XbeZZKcd/dEQQIgF7zdJi6GyYCAggA
        """)

    private static func decode(_ base64: String) -> Data {
        Data(base64Encoded: base64, options: .ignoreUnknownCharacters) ?? Data()
    }
}
