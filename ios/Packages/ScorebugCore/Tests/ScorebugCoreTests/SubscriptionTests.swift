import Foundation
import XCTest
@testable import ScorebugCore

final class SubscriptionTests: XCTestCase {
    func testEntitlementViewDecodesProtocolShapeAndLegacyFallbacks() throws {
        // Exact wire shape from packages/protocol/src/billing.ts (`status` + `autoRenew` + `maxVideoProfile`).
        let protocolJSON = """
        {"tier":"pro","status":"active","productId":"live.scorebug.app.team.pro.yearly","expiresAt":"2027-01-15T12:00:00.000Z","autoRenew":true,"maxVideoProfile":"1080p30"}
        """
        let pro = try JSONDecoder().decode(EntitlementView.self, from: Data(protocolJSON.utf8))
        XCTAssertTrue(pro.active)
        XCTAssertEqual(pro.tier, .pro)
        XCTAssertEqual(pro.status, .active)
        XCTAssertEqual(pro.productId, SubscriptionProductID.teamProYearly)
        XCTAssertEqual(pro.expiresAt, ServerDate.parse("2027-01-15T12:00:00.000Z"))
        XCTAssertTrue(pro.willRenew)
        XCTAssertEqual(pro.maxVideoProfile, .fullHD1080)
        XCTAssertTrue(pro.isAppleManaged)
        XCTAssertEqual(pro.shortLabel, "Pro · 1080p")

        // Expired entitlement has tier "free", status "expired", active == false.
        let expiredJSON = """
        {"tier":"free","status":"expired","productId":"live.scorebug.app.team.hd.monthly","expiresAt":"2026-01-01T00:00:00.000Z","autoRenew":false,"maxVideoProfile":null}
        """
        let expired = try JSONDecoder().decode(EntitlementView.self, from: Data(expiredJSON.utf8))
        XCTAssertFalse(expired.active)
        XCTAssertEqual(expired.tier, .free)
        XCTAssertEqual(expired.status, .expired)
        XCTAssertNil(expired.maxVideoProfile)
        XCTAssertEqual(expired.shortLabel, "Free")

        // Epoch-ms date compatibility and comp source.
        let ms: Double = 1_800_000_000_000
        let epochJSON = """
        {"active":true,"tier":"hd","productId":null,"expiresAt":\(ms),"willRenew":false,"source":"comp"}
        """
        let comp = try JSONDecoder().decode(EntitlementView.self, from: Data(epochJSON.utf8))
        XCTAssertTrue(comp.active)
        XCTAssertEqual(comp.tier, .hd)
        XCTAssertNil(comp.productId)
        XCTAssertEqual(comp.expiresAt, Date(timeIntervalSince1970: ms / 1000.0))
        XCTAssertFalse(comp.willRenew)
        XCTAssertEqual(comp.source, .comp)
        XCTAssertFalse(comp.isAppleManaged)
        XCTAssertEqual(comp.shortLabel, "HD · 720p")

        // Unknown future tier/source/status decode safely without throwing.
        let futureJSON = """
        {"tier":"enterprise","status":"paused","productId":null,"expiresAt":null,"autoRenew":false,"maxVideoProfile":null,"source":"google_play"}
        """
        let future = try JSONDecoder().decode(EntitlementView.self, from: Data(futureJSON.utf8))
        XCTAssertFalse(future.active)
        XCTAssertEqual(future.tier, .unknown)
        XCTAssertEqual(future.status, .unknown)
        XCTAssertEqual(future.source, .unknown)
        XCTAssertFalse(future.isAppleManaged)
        XCTAssertNil(future.expiresAt)
        XCTAssertEqual(future.shortLabel, "Free")
    }

    func testStripeSourceAndPlanLimitsDecodeAndRoundTrip() throws {
        // Stripe-managed Team Pro entitlement with multi-team & concurrent stream limits.
        let stripeProJSON = """
        {"active":true,"tier":"pro","status":"active","productId":"price_team_pro_yearly","expiresAt":"2027-05-01T00:00:00.000Z","autoRenew":true,"maxVideoProfile":"1080p30","source":"stripe","maxConcurrentStreams":1,"maxTeams":3,"planKey":"team_pro"}
        """
        let stripePro = try JSONDecoder().decode(EntitlementView.self, from: Data(stripeProJSON.utf8))
        XCTAssertTrue(stripePro.active)
        XCTAssertEqual(stripePro.tier, .pro)
        XCTAssertEqual(stripePro.source, .stripe)
        XCTAssertFalse(stripePro.isAppleManaged)
        XCTAssertEqual(stripePro.maxConcurrentStreams, 1)
        XCTAssertEqual(stripePro.maxTeams, 3)
        XCTAssertEqual(stripePro.planKey, "team_pro")
        XCTAssertEqual(stripePro.shortLabel, "Pro · 1080p")

        // Stripe-managed Club Pro entitlement with higher limits and Club label.
        let clubProJSON = """
        {"active":true,"tier":"pro","status":"active","productId":"price_club_pro_yearly","expiresAt":"2027-05-01T00:00:00.000Z","autoRenew":true,"maxVideoProfile":"1080p30","source":"stripe","maxConcurrentStreams":5,"maxTeams":20,"planKey":"club_pro"}
        """
        let clubPro = try JSONDecoder().decode(EntitlementView.self, from: Data(clubProJSON.utf8))
        XCTAssertEqual(clubPro.source, .stripe)
        XCTAssertFalse(clubPro.isAppleManaged)
        XCTAssertEqual(clubPro.maxConcurrentStreams, 5)
        XCTAssertEqual(clubPro.maxTeams, 20)
        XCTAssertEqual(clubPro.planKey, "club_pro")
        XCTAssertEqual(clubPro.shortLabel, "Club Pro · 1080p")

        // Round-trip encode/decode preserves source and limits.
        let encoded = try JSONEncoder().encode(clubPro)
        let roundTripped = try JSONDecoder().decode(EntitlementView.self, from: encoded)
        XCTAssertEqual(roundTripped, clubPro)

        // Legacy server without `source` is Apple-managed only when productId is present.
        let legacyWithProduct = EntitlementView(active: true, tier: .hd, productId: SubscriptionProductID.teamHDMonthly, source: nil)
        XCTAssertTrue(legacyWithProduct.isAppleManaged)
        let legacyWithoutProduct = EntitlementView(active: true, tier: .hd, productId: nil, source: nil)
        XCTAssertFalse(legacyWithoutProduct.isAppleManaged)

        // TeamPlanView decodes and round-trips optional limit and planKey fields.
        let planJSON = """
        {"tier":"pro","source":"subscription","canStream":true,"maxVideoProfile":"1080p30","trialAvailable":false,"compUntil":null,"expiresAt":"2027-06-01T00:00:00Z","maxConcurrentStreams":3,"maxTeams":10,"planKey":"club_pro"}
        """
        let plan = try JSONDecoder().decode(TeamPlanView.self, from: Data(planJSON.utf8))
        XCTAssertEqual(plan.maxConcurrentStreams, 3)
        XCTAssertEqual(plan.maxTeams, 10)
        XCTAssertEqual(plan.planKey, "club_pro")
        let planRoundTrip = try JSONDecoder().decode(TeamPlanView.self, from: try JSONEncoder().encode(plan))
        XCTAssertEqual(planRoundTrip, plan)
    }

    func testTeamPlanViewDecodesAllTiersAndProtocolFields() throws {
        let trialJSON = """
        {"tier":"trial","source":"trial","canStream":true,"maxVideoProfile":"720p30","trialAvailable":true,"compUntil":null,"expiresAt":null}
        """
        let trial = try JSONDecoder().decode(TeamPlanView.self, from: Data(trialJSON.utf8))
        XCTAssertEqual(trial.tier, .trial)
        XCTAssertEqual(trial.source, .trial)
        XCTAssertTrue(trial.canStream)
        XCTAssertEqual(trial.maxVideoProfile, .hd720)
        XCTAssertTrue(trial.trialAvailable)
        XCTAssertNil(trial.expiresAt)

        // Free tier has maxVideoProfile: null on the wire.
        let freeJSON = """
        {"tier":"free","source":"free","canStream":false,"maxVideoProfile":null,"trialAvailable":false,"compUntil":null,"expiresAt":null}
        """
        let free = try JSONDecoder().decode(TeamPlanView.self, from: Data(freeJSON.utf8))
        XCTAssertEqual(free.tier, .free)
        XCTAssertEqual(free.source, .free)
        XCTAssertFalse(free.canStream)
        XCTAssertEqual(free.maxVideoProfile, .hd720)

        let proJSON = """
        {"tier":"pro","source":"subscription","canStream":true,"maxVideoProfile":"1080p30","trialAvailable":false,"compUntil":null,"expiresAt":"2027-06-01T00:00:00Z"}
        """
        let pro = try JSONDecoder().decode(TeamPlanView.self, from: Data(proJSON.utf8))
        XCTAssertEqual(pro.tier, .pro)
        XCTAssertEqual(pro.source, .subscription)
        XCTAssertEqual(pro.maxVideoProfile, .fullHD1080)
        XCTAssertEqual(pro.maxVideoProfile.height, 1080)
        XCTAssertEqual(pro.expiresAt, ServerDate.parse("2027-06-01T00:00:00Z"))

        let futureJSON = """
        {"tier":"ultra","source":"promo","canStream":true,"maxVideoProfile":"2160p60","trialAvailable":false,"compUntil":null,"expiresAt":null}
        """
        let future = try JSONDecoder().decode(TeamPlanView.self, from: Data(futureJSON.utf8))
        XCTAssertEqual(future.tier, .unknown)
        XCTAssertEqual(future.source, .unknown)
        XCTAssertEqual(future.maxVideoProfile, .hd720)
    }

    func testMeAndTeamDetailDecodeWithAndWithoutSubscriptionFields() throws {
        let meWithEntitlement = """
        {"person":{"id":"p1","email":"jd@example.com","name":"JD","picture":null,"access":"adult"},"identities":[],"teams":[],"entitlement":{"active":true,"tier":"hd","productId":"live.scorebug.app.team.hd.monthly","expiresAt":"2027-02-01T00:00:00.000Z","willRenew":true,"source":"apple"},"serverTime":"2026-12-01T00:00:00.000Z"}
        """
        let me = try JSONDecoder().decode(Me.self, from: Data(meWithEntitlement.utf8))
        XCTAssertEqual(me.entitlement?.tier, .hd)
        XCTAssertEqual(me.entitlement?.active, true)

        let detailWithPlan = """
        {"team":{"id":"t1","name":"Eagles","shortName":"EAG","color":"#2563EB","slug":"eagles"},"role":"owner","members":[],"invites":[],"youtube":null,"plan":{"tier":"free","canStream":false,"maxVideoProfile":"720p30","trialAvailable":false,"expiresAt":null},"serverTime":"2026-12-01T00:00:00.000Z"}
        """
        let detail = try JSONDecoder().decode(TeamDetail.self, from: Data(detailWithPlan.utf8))
        XCTAssertEqual(detail.plan?.tier, .free)
        XCTAssertEqual(detail.plan?.canStream, false)
    }

    func testScheduleStreamAndCameraStateDecodeVideoProfileAndMaxHeight() throws {
        let fixture = try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "team-stream-v1", withExtension: "json", subdirectory: "Fixtures")))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture) as? [String: Any])

        var schedule = try XCTUnwrap(root["schedule"] as? [String: Any])
        var stream = try XCTUnwrap(schedule["stream"] as? [String: Any])
        stream["videoProfile"] = "720p30"
        schedule["stream"] = stream
        schedule["plan"] = ["tier": "hd", "canStream": true, "maxVideoProfile": "720p30", "trialAvailable": false, "expiresAt": "2027-03-01T00:00:00.000Z"]
        let decodedSchedule = try JSONDecoder().decode(ScheduleResponse.self, from: JSONSerialization.data(withJSONObject: schedule))
        XCTAssertEqual(decodedSchedule.stream.videoProfile, .hd720)
        XCTAssertEqual(decodedSchedule.plan?.tier, .hd)
        XCTAssertEqual(decodedSchedule.plan?.maxVideoProfile, .hd720)

        var camera = try XCTUnwrap(root["cameraState"] as? [String: Any])
        camera["maxVideoHeight"] = 720
        let decodedCamera = try JSONDecoder().decode(CameraState.self, from: JSONSerialization.data(withJSONObject: camera))
        XCTAssertEqual(decodedCamera.maxVideoHeight, 720)
    }

    func testSyncSubscriptionPostsSignedTransactions() async throws {
        final class Box: @unchecked Sendable { var request: URLRequest? }
        let box = Box()
        let responseBody = """
        {"entitlement":{"active":true,"tier":"pro","productId":"live.scorebug.app.team.pro.monthly","expiresAt":"2027-01-01T00:00:00.000Z","willRenew":true,"source":"apple"},"serverTime":"2026-12-01T00:00:00.000Z"}
        """
        let client = MatchHTTPClient(endpoint: try ScoringEndpoint("https://scorebug.live"), transport: { request in
            box.request = request
            return (Data(responseBody.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let entitlement = try await client.syncSubscription(signedTransactions: ["jws-1", "jws-2"], token: "session")
        XCTAssertEqual(entitlement.tier, .pro)
        XCTAssertTrue(entitlement.active)
        let req = try XCTUnwrap(box.request)
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.path, "/v1/me/subscription/sync")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer session")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: [String]])
        XCTAssertEqual(body, ["signedTransactions": ["jws-1", "jws-2"]])
    }

    func testStartStreamSendsOptionalVideoProfileAndRecognizesSubscriptionRefusals() async throws {
        final class Box: @unchecked Sendable { var body: [String: Any]? }
        let box = Box()
        let streamReply = """
        {"stream":{"id":"s1","state":"live","startedAt":"2026-12-01T00:00:00.000Z","endsAt":"2026-12-01T14:00:00.000Z","endingSoon":false,"onAirMatchId":null,"nextMatchId":null,"showCameraBetweenMatches":false,"camera":null,"health":null,"youtube":null,"posterUrl":null,"videoProfile":"1080p30"},"serverTime":"2026-12-01T00:00:00.000Z"}
        """
        let okClient = MatchHTTPClient(endpoint: try ScoringEndpoint("https://scorebug.live"), transport: { request in
            box.body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
            return (Data(streamReply.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let started = try await okClient.team("t1").startStream(videoProfile: .fullHD1080, token: "s")
        XCTAssertEqual(started.videoProfile, .fullHD1080)
        XCTAssertEqual(box.body?["videoProfile"] as? String, "1080p30")

        for (code, isSub, isUpgrade, isStreamLimit, isTeamLimit) in [
            ("subscription_required", true, false, false, false),
            ("upgrade_required", false, true, false, false),
            ("stream_limit_reached", false, false, true, false),
            ("team_limit_reached", false, false, false, true),
        ] {
            let client = MatchHTTPClient(endpoint: try ScoringEndpoint("https://scorebug.live"), transport: { request in
                (Data(#"{"error":"\#(code)"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!)
            })
            do {
                _ = try await client.team("t1").startStream(videoProfile: .fullHD1080, token: "s")
                XCTFail("Expected StreamRefusal(\(code))")
            } catch let refusal as StreamRefusal {
                XCTAssertEqual(refusal.code, code)
                XCTAssertEqual(refusal.requiresSubscription, isSub)
                XCTAssertEqual(refusal.requiresUpgrade, isUpgrade)
                XCTAssertEqual(refusal.isStreamLimitReached, isStreamLimit)
                XCTAssertEqual(refusal.isTeamLimitReached, isTeamLimit)
            }
        }
    }
}
