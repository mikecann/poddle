Feature: Signing in
  As someone opening Poddle
  I want to sign in and land on my Up Next
  So my shows and queue follow me between devices

  Scenario: Test sign-in lands on Up Next
    Given the listener follows "Morning Tones" with "Sunrise in A" and "Breakfast in C" in Up Next
    When they open Poddle and sign in
    Then they're on Up Next
    And the mini player shows "Sunrise in A"
    And Up Next lists "Breakfast in C"

  Scenario: Sign in with Apple uses the iPhone's own Apple sheet
    Given the listener follows "Morning Tones" with "Sunrise in A" in Up Next
    When they open Poddle and sign in with Apple
    Then they're on Up Next
    And the mini player shows "Sunrise in A"

  Scenario: Someone who isn't invited sees the invite-only message
    When "stranger@poddle.test" opens Poddle and tries to sign in
    Then the sign-in screen says "Poddle is invite-only for now."
    And they're still signed out

  Scenario: Signing out returns to sign-in and hides the library
    Given the listener follows "Morning Tones" with "Sunrise in A" in Up Next
    And they've opened Poddle signed in
    When they sign out from Profile
    Then they're still signed out
    And nothing from "Morning Tones" is on screen

  Scenario: Deleting the account signs out and removes it
    Given the listener follows "Morning Tones"
    And they've opened Poddle signed in
    When they delete their account from Profile
    Then they're still signed out
    And the listener has no account any more

  Scenario: An online device signs out when its account is deleted elsewhere
    Given the listener follows "Morning Tones" with "Sunrise in A" in Up Next
    And they've opened Poddle signed in
    When they press play in the mini player
    Then it's playing
    When their account is deleted on another device
    Then they're still signed out
    And nothing from "Morning Tones" is on screen

  Scenario: An expired session stops playback and cancels Undo while keeping the cached library
    Given the listener follows "Morning Tones" with "Sunrise in A" and "Breakfast in C" in Up Next
    And they've opened Poddle before their session expires during playback
    When they archive "Breakfast in C" from its menu
    Then the Undo toast says "Archived"
    When they press play in the mini player
    Then they're still signed out
    And no Undo action is available
    And playback has stopped and their cached library is kept

  Scenario: A delayed deletion receipt only clears the previous account
    Given the listener follows "Morning Tones" with "Sunrise in A" in Up Next
    And another account was deleted while this device kept its receipt
    And they've opened Poddle with the old receipt delayed until playback
    When they press play in the mini player
    Then it's playing
    And the old account's files are gone and current playback and files remain

  Scenario: A failed old cleanup leaves the current account connected
    Given the listener follows "Morning Tones" with "Sunrise in A" in Up Next
    And another account was deleted while this device kept its receipt
    And they've opened Poddle while the old cleanup cannot yet finish
    When they press play in the mini player
    Then it's playing
    And the old cleanup waits without affecting the current account

  Scenario: A deletion that loses its reply still signs out
    Given the listener follows "Morning Tones"
    And they've opened Poddle signed in with a lost deletion reply
    When they delete their account from Profile
    Then they're still signed out
    And the listener has no account any more

  Scenario: Relaunching after deletion finishes clearing local data
    Given the listener follows "Morning Tones" with "Sunrise in A" in Up Next
    And they've opened Poddle signed in and pause cleanup after deleting
    When they delete their account from Profile
    And they relaunch Poddle without resetting local data
    Then they're still signed out
    And deleted account files are gone
