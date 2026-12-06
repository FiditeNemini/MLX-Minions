import Foundation
import MinionsEngine
import Testing

// hf-onboarding: the team's private model repo needs a token, which must reach only
// huggingface.co. Hugging Face answers /resolve/ with a redirect to its CDN.
@Suite struct HubAuthorizationTests {
    @Test func tokenGoesToHuggingFaceOverHTTPSOnly() {
        let hub = URL(string: "https://huggingface.co/FiditeNemini/mlx-minions/resolve/abc/x.json")!
        #expect(HubAuthorization.header(for: hub, token: "hf_x") == "Bearer hf_x")
        #expect(HubAuthorization.header(for: URL(string: "http://huggingface.co/a")!, token: "hf_x") == nil)
        #expect(HubAuthorization.header(for: URL(string: "https://cdn-lfs.hf.co/a")!, token: "hf_x") == nil)
        #expect(
            HubAuthorization.header(for: URL(string: "https://huggingface.co.evil.com/a")!, token: "hf_x")
                == nil
        )
        #expect(HubAuthorization.header(for: hub, token: nil) == nil)
        #expect(HubAuthorization.header(for: hub, token: "  ") == nil)
    }

    @Test func redirectAwayFromTheHubDropsTheToken() {
        var request = URLRequest(url: URL(string: "https://cas-bridge.xethub.hf.co/blob?sig=1")!)
        request.setValue("Bearer hf_x", forHTTPHeaderField: "Authorization")
        let redirected = HubAuthorization.redirect(request)
        #expect(redirected.value(forHTTPHeaderField: "Authorization") == nil)

        var same = URLRequest(url: URL(string: "https://huggingface.co/other")!)
        same.setValue("Bearer hf_x", forHTTPHeaderField: "Authorization")
        #expect(HubAuthorization.redirect(same).value(forHTTPHeaderField: "Authorization") == "Bearer hf_x")
    }
}
