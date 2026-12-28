import XCTest

/// features/app/sign-in.feature
final class SignInSteps: StepModule {
    override class func register(_ s: StepRegistry) {
        s.when("{string} opens Poddle and tries to sign in") { w, a in
            w.email = a.string(0)
            w.launch(signedInAs: a.string(0))
        }

        // The simulator has no Apple Account, so the system's Sign in with Apple sheet is the
        // one part this can't drive. `-PoddleFakeAppleSignIn` has the app ask the fixture
        // server's stand-in for Apple for the identity token instead; everything after that
        // (the nonce, the backend checking the token against the stand-in's keys, the
        // session) is the real path.
        s.when("they open Poddle and sign in with Apple") { w, _ in
            w.launch(signedInAs: nil, extra: [
                "-PoddleFakeAppleSignIn", w.email,
                "-PoddleFakeAppleURL", "\(w.config.fixtureUrl)/apple",
            ])
            try w.tap("signIn.apple")
        }

        s.then("the sign-in screen says {string}") { w, a in
            let error = try w.waitFor("signIn.error", timeout: 20, "the sign-in error")
            try w.eventually("the error to say \(a.string(0))") { error.staticTexts[a.string(0)].exists || error.label.contains(a.string(0)) }
        }

        s.when("they sign out from Profile") { w, _ in
            try w.goTo(tab: "profile")
            try w.tap("settings.signOut")
            // The confirmation sheet's button.
            let confirm = w.app.buttons["Sign Out"].firstMatch
            try w.eventually("the sign-out confirmation") { w.app.sheets.buttons["Sign Out"].exists || w.app.buttons.matching(identifier: "Sign Out").count > 1 }
            (w.app.sheets.buttons["Sign Out"].exists ? w.app.sheets.buttons["Sign Out"] : confirm).tap()
        }

        s.then("nothing from {string} is on screen") { w, a in
            try w.eventually("\(a.string(0)) to be gone") {
                !w.app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", a.string(0))).firstMatch.exists
                    && !w.app.staticTexts["Sunrise in A"].exists
            }
        }

        s.when("they delete their account from Profile") { w, _ in
            try w.goTo(tab: "profile")
            try w.tap("settings.deleteAccount")
            let first = w.app.buttons["Delete Account"].firstMatch
            guard first.waitForExistence(timeout: 10) else { throw World.Failure("No \"Delete Account\" confirmation") }
            first.tap()
            let sure = w.app.alerts.buttons["Delete Everything"].firstMatch
            guard sure.waitForExistence(timeout: 10) else { throw World.Failure("No \"Are you sure?\" alert") }
            sure.tap()
        }

        s.when("their account is deleted on another device") { w, _ in
            try w.call("deleteAccount", ["email": w.email])
        }

        s.given("another account was deleted while this device kept its receipt") { w, _ in
            let email = w.config.users["friend"] ?? "friend@poddle.test"
            let result = try w.call("signUp", ["email": email])
            guard let tokens = result["tokens"] as? [String: Any], let userId = tokens["userId"] as? String else { throw World.Failure("No retired fixture identity") }
            let receipt = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
            try w.call("deleteAccount", ["email": email, "requestId": receipt])
            w.memo["oldUserId"] = userId
            w.memo["oldReceipt"] = receipt
        }

        func openWithOldReceipt(_ w: World, failing: Bool) throws {
            w.launchExtras = ["-PoddlePendingDeletedOwner", w.memo["oldUserId"]!, "-PoddlePendingDeletionReceipt", w.memo["oldReceipt"]!,
                              "-PoddleReleaseOldReceiptWhilePlaying", "YES", "-PoddleFailRetiredCleanup", failing ? "YES" : "NO"]
            try CommonSteps.openSignedIn(w)
        }
        s.given("they've opened Poddle with the old receipt delayed until playback") { w, _ in try openWithOldReceipt(w, failing: false) }
        s.given("they've opened Poddle while the old cleanup cannot yet finish") { w, _ in try openWithOldReceipt(w, failing: true) }
        s.then("the old account's files are gone and current playback and files remain") { w, _ in
            let state = try w.waitFor("account.ownerCleanup", timeout: 20, "owner-scoped cleanup")
            try w.eventually("only the retired account to be cleared", timeout: 20) { state.label == "Other account cleared; playback kept" }
            XCTAssertTrue(w.isPlaying(), "Current account playback stopped during another account's cleanup")
        }
        s.then("the old cleanup waits without affecting the current account") { w, _ in
            let state = try w.waitFor("account.ownerCleanup", timeout: 20, "the failed old-account cleanup")
            try w.eventually("current playback and files to remain while cleanup waits", timeout: 20) { state.label == "Cleanup waiting; current account ready" }
            XCTAssertTrue(w.isPlaying(), "A failed cleanup disconnected the current account")
        }

        s.given("they've opened Poddle before their session expires during playback") { w, _ in
            let result = try w.call("signUp", ["email": w.email])
            guard let tokens = result["tokens"] as? [String: Any], let userId = tokens["userId"] as? String else { throw World.Failure("No listener session") }
            w.launchExtras = ["-PoddleExpireSessionWhilePlaying", "YES", "-PoddleDelayAccountTeardown", "YES", "-PoddleVerifyRetainedUserId", userId]
            try CommonSteps.openSignedIn(w)
        }

        s.then("playback has stopped and their cached library is kept") { w, _ in
            let state = try w.waitFor("signIn.sessionEnded", timeout: 20, "the expired-session teardown")
            try w.eventually("playback and account UI to stop after the live actor retired, keeping the ordinary cache", timeout: 20) {
                state.label == "Stopped with cache kept"
            }
        }

        s.then("no Undo action is available") { w, _ in
            try w.waitGone("undoToast", timeout: 5)
            XCTAssertFalse(w.element("undoToast.undo").exists)
        }

        s.given("they've opened Poddle signed in with a lost deletion reply") { w, _ in
            w.launchExtras = ["-PoddleDropDeletionReply", "YES"]
            try CommonSteps.openSignedIn(w)
        }

        s.given("they've opened Poddle signed in and pause cleanup after deleting") { w, _ in
            let session = try w.call("signUp", ["email": w.email])
            guard let tokens = session["tokens"] as? [String: Any], let userId = tokens["userId"] as? String else {
                throw World.Failure("No listener identity for the cleanup check")
            }
            w.memo["deletedUserId"] = userId
            w.launchExtras = ["-PoddlePauseDeletionCleanup", "YES", "-PoddleSeedDeletionFiles", "YES"]
            try CommonSteps.openSignedIn(w)
        }

        s.when("they relaunch Poddle without resetting local data") { w, _ in
            try w.waitFor("signIn.apple", timeout: 20, "sign-out before interrupting cleanup")
            w.launch(signedInAs: nil, fresh: false, extra: ["-PoddlePauseDeletionCleanup", "NO",
                "-PoddleVerifyDeletionUserId", w.memo["deletedUserId"]!])
        }

        s.then("deleted account files are gone") { w, _ in
            let state = try w.waitFor("signIn.deletedFiles", timeout: 20, "the local deletion check")
            try w.eventually("cache, outbox, media and cleanup marker to be cleared", timeout: 20) { state.label == "Cleared" }
            try XCUIScreen.main.screenshot().pngRepresentation.write(to: FeatureFiles.repo.appending(path: "e2e/.runtime/deletion-cleared.png"))
        }

        s.then("the listener has no account any more") { w, _ in
            try w.eventually("the account to be gone", timeout: 20) {
                (try w.call("user", ["email": w.config.users["listener"]!])["exists"] as? Bool) == false
            }
        }
    }
}
