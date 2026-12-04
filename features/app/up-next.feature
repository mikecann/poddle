Feature: Up Next
  As a listener
  I want to arrange my queue by hand
  So I hear things in the order I want, and can take back a slip

  Background:
    Given the listener follows "Morning Tones" with "Sunrise in A", "Breakfast in C" and "Commute in D" in Up Next
    And they also follow "Evening Echoes" with "Dusk" at the end of Up Next
    And they've opened Poddle signed in

  Scenario: Reorder by dragging
    When they drag "Dusk" above "Breakfast in C"
    Then Up Next lists "Dusk", "Breakfast in C" then "Commute in D"
    And Up Next on the server is "Sunrise in A", "Dusk", "Breakfast in C" and "Commute in D"

  Scenario: Archive, then Undo puts it back in the same place
    When they archive "Breakfast in C" from its menu
    Then the Undo toast says "Archived"
    And Up Next lists "Commute in D" then "Dusk"
    When they press Undo
    Then Up Next lists "Breakfast in C", "Commute in D" then "Dusk"
    And "Breakfast in C" isn't archived

  Scenario: Remove with a swipe, then Undo
    When they swipe "Commute in D" left to remove it
    Then the Undo toast says "Removed"
    And Up Next lists "Breakfast in C" then "Dusk"
    When they press Undo
    Then Up Next lists "Breakfast in C", "Commute in D" then "Dusk"
    And Up Next on the server is "Sunrise in A", "Breakfast in C", "Commute in D" and "Dusk"

  Scenario: Mark played with a long swipe, then Undo
    When they swipe "Breakfast in C" all the way left to mark it played
    Then the Undo toast says "Played"
    And Up Next lists "Commute in D" then "Dusk"
    And "Breakfast in C" is played
    When they press Undo
    Then Up Next lists "Breakfast in C", "Commute in D" then "Dusk"
    And "Breakfast in C" isn't played

  Scenario: The end of a long Up Next scrolls clear of the mini player
    Given they've also queued every episode of "Priority Pings", "Chapter Chimes" and "Evening Echoes"
    When they scroll to the end of Up Next
    Then "Twilight" and the end of the list sit above the mini player

  Scenario: Sort Up Next by priority shows and newest first
    When they set the queue order to "Newest first" and prioritize "Evening Echoes"
    Then the mini player shows "Dusk"
    And Up Next lists "Commute in D", "Breakfast in C" then "Sunrise in A"
    And Up Next on the server is "Dusk", "Commute in D", "Breakfast in C" and "Sunrise in A"
