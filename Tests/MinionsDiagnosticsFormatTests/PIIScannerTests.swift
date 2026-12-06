import Foundation
import MinionsDiagnosticsFormat
import Testing

// tel-format: the Log Reader's PII scan and redacted export (spec §6).
struct PIIScannerTests {
    let scanner = PIIScanner(
        context: .init(
            homeDirectory: "/Users/jdoe",
            userName: "jdoe",
            hostNames: ["Janes-MacBook-Pro"],
            watchList: ["Ada Lovelace"]
        )
    )

    func kinds(_ text: String) -> [PIIKind] { scanner.scan(text).map(\.kind) }

    @Test func luhn() {
        #expect(Luhn.isValid("4111111111111111"))
        #expect(Luhn.isValid("4111 1111 1111 1111"))
        #expect(!Luhn.isValid("4111111111111112"))
        #expect(!Luhn.isValid("12"))
    }

    @Test func eachDetectorFindsItsKind() {
        #expect(kinds("mail jane@example.com now") == [.email])
        #expect(kinds("open /Users/jdoe/Projects/x.swift") == [.homePath])
        #expect(kinds("open /Users/someone/x") == [.homePath])
        #expect(kinds("signed in as jdoe today") == [.userName])
        #expect(kinds("on Janes-MacBook-Pro and printer.local") == [.hostName, .hostName])
        #expect(kinds("from 192.168.1.20") == [.ipAddress])
        #expect(kinds("from fe80::1ff:fe23:4567:890a") == [.ipAddress])
        #expect(kinds("nic a4:83:e7:12:34:56") == [.macAddress])
        #expect(kinds("call +61 412 345 678") == [.phoneNumber])
        #expect(kinds("call (555) 123-4567") == [.phoneNumber])
        #expect(kinds("card 4111 1111 1111 1111") == [.cardNumber])
        // tel-reader: telemetry is full of floats; a Luhn-valid fraction or float isn't a card.
        #expect(kinds(#""decodeSeconds": 5.714593477019948"#) == [])
        #expect(kinds("ratio 4111111111111111.5") == [])
        #expect(kinds("key sk-abcdefghijklmnopqrstuvwx1234") == [.secret])
        #expect(kinds("token ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZabcdef1234") == [.secret])
        #expect(kinds("hf_AbCdEfGhIjKlMnOpQrStUvWxYz12345678") == [.secret])
        #expect(kinds("AKIAIOSFODNN7EXAMPLE") == [.secret])
        #expect(
            kinds(
                "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"
            )
                == [.secret]
        )
        #expect(kinds("x Zq8Rk2Lm9Np4Tv7Wx3Yb6Cd1Fg5Hj0KsQ2e y") == [.secret])
        #expect(
            kinds(
                "-----BEGIN OPENSSH PRIVATE KEY-----\\nb3BlbnNzaC1rZXk=\\n-----END OPENSSH PRIVATE KEY-----"
            )
                == [.privateKey]
        )
        #expect(kinds("written by Ada Lovelace.") == [.watchedName])
    }

    // What a telemetry record is full of and must not drown the scan.
    @Test func ordinaryRecordContentIsNotFlagged() {
        for text in [
            "5BAE445E-1C2D-4E5F-8A9B-0C1D2E3F4A5B",
            "2026-12-03T09:05:29.661+11:00",
            "09:05:29",
            "version 0.1.3 build 282",
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            "127.0.0.1 and ::1 and 0.0.0.0",
            "The model returned nothing after 40 steps and 28670 tokens.",
            "Qwen3.5-4B-thinking-mlx-8bit",
            "budget: step limit reached",
            "4111111111111112",
            "/Users/Shared/data",
            "1234 5678",
        ] {
            #expect(kinds(text).isEmpty, "\(text): \(kinds(text))")
        }
    }

    @Test func hitsCarryTheirLineSoTheReaderCanJumpToTheRecord() {
        let text = "{\"a\":\"ok\"}\n{\"a\":\"jane@example.com\"}\n{\"a\":\"from 10.0.0.5\"}\n"
        let hits = scanner.scanLines(text)
        #expect(hits.map(\.line) == [2, 3])
        #expect(hits.map(\.match) == ["jane@example.com", "10.0.0.5"])
    }

    @Test func redactionUsesStablePlaceholdersAcrossFiles() {
        var redactor = PIIRedactor(scanner: scanner)
        let first = redactor.redact("jane@example.com wrote to bob@example.com from /Users/jdoe/x")
        let second = redactor.redact("again jane@example.com on 10.0.0.5")
        #expect(first == "<email-1> wrote to <email-2> from <home>/x")
        #expect(second == "again <email-1> on <ip-1>")
        #expect(redactor.replacements == 5)
        #expect(scanner.scan(first + second).isEmpty)
    }

    @Test func redactionKeepsJSONLinesValid() throws {
        var redactor = PIIRedactor(scanner: scanner)
        let line = #"{"path":"/Users/someone/a b","user":"jdoe","key":"sk-abcdefghijklmnopqrstuvwx1234"}"#
        let out = redactor.redact(line)
        #expect(out == #"{"path":"/Users/<user>/a b","user":"<user>","key":"<secret-1>"}"#)
        _ = try JSONSerialization.jsonObject(with: Data(out.utf8))
    }
}
