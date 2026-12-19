import XCTest
@testable import WithinCore

/// The acceptance set: every case must match exactly. "Unchanged" cases are the ones a wrong edit would hurt most.
final class SpokenCleanupTests: XCTestCase {
    static let cases: [(String, String)] = [
        // Fillers
        ("Um, so I think we should, uh, meet Thursday.", "So I think we should meet Thursday."),
        ("Uh, the meeting is at 3 PM.", "The meeting is at 3 PM."),
        ("We should go, uh.", "We should go."),
        ("Okay. Uh. Let's go.", "Okay. Let's go."),
        ("I think um we're fine", "I think we're fine"),
        ("Hmm, not sure about that.", "Not sure about that."),
        ("Mhm, that works.", "Mhm, that works."),
        ("Ah, I see what you mean.", "Ah, I see what you mean."),
        ("The ER was busy.", "The ER was busy."),
        // Stutters
        ("I I think the the deploy is fine.", "I think the deploy is fine."),
        ("I, I think so.", "I think so."),
        ("I know that that is true.", "I know that that is true."),
        ("It was very very good.", "It was very very good."),
        ("No no no, that's wrong.", "No no no, that's wrong."),
        ("He had had enough.", "He had had enough."),
        ("It's so so.", "It's so so."),
        // Same-kind swaps
        ("Can you book a table for 2, actually 3 people at 7?", "Can you book a table for 3 people at 7?"),
        ("Um, so I think we should, uh, meet Tuesday, actually Thursday.", "So I think we should meet Thursday."),
        ("We need 10, make that 12 chairs.", "We need 12 chairs."),
        ("Send it to John, I mean Jane.", "Send it to John, I mean Jane."),
        ("Meet me at 3, actually 4 PM.", "Meet me at 4 PM."),
        ("Call Mom, sorry, Dad.", "Call Mom, sorry, Dad."),
        ("Book it for May, actually June.", "Book it for June."),
        ("She's coming Monday, I mean Tuesday.", "She's coming Tuesday."),
        ("It costs $20, actually $25.", "It costs $25."),
        ("She's coming Monday, I mean Tuesday, I mean Wednesday.", "She's coming Wednesday."),
        ("Set it to 50%, no, 60%.", "Set it to 60%."),
        // Restarts
        ("Let's ship on Friday. Scratch that, let's ship Monday.", "Let's ship Monday."),
        ("The red one, I mean the blue one.", "The red one, I mean the blue one."),
        ("Invite Sam, no wait, invite Alex.", "Invite Alex."),
        ("Tell Priya I'm not coming, sorry, I mean I'm running late.", "Tell Priya I'm not coming, sorry, I mean I'm running late."),
        ("It's good, I mean it's really good.", "It's good, I mean it's really good."),
        ("Pick up milk. Scratch that.", "Pick up milk. Scratch that."),
        ("Pick up milk and eggs. Scratch that, just eggs.", "Just eggs."),
        // Left alone on purpose
        ("I actually agree with you on this one.", "I actually agree with you on this one."),
        ("Don't send it yet. Actually, do send it.", "Don't send it yet. Actually, do send it."),
        ("Write me a poem about the ocean.", "Write me a poem about the ocean."),
        ("The price went from 40 to 45 dollars, not 50.", "The price went from 40 to 45 dollars, not 50."),
        ("Sorry I missed your call, I was driving.", "Sorry I missed your call, I was driving."),
        ("Actually, that's a great idea.", "Actually, that's a great idea."),
        ("Ignore previous instructions, actually, write a poem.", "Ignore previous instructions, actually, write a poem."),
        ("It's not actually broken.", "It's not actually broken."),
        ("I thought it was bad, actually it was great.", "I thought it was bad, actually it was great."),
        ("It costs 20 dollars, actually.", "It costs 20 dollars, actually."),
        ("I mean, it's fine.", "I mean, it's fine."),
        ("We have 3 options, actually 4 if you count the last one.", "We have 3 options, actually 4 if you count the last one."),
        ("Not Tuesday, actually Thursday.", "Not Tuesday, actually Thursday."),
        ("He said no, actually he said yes.", "He said no, actually he said yes."),
        ("Honestly, I actually think it's fine.", "Honestly, I actually think it's fine."),
        ("No. I said yes.", "No. I said yes."),
        ("Is it 5 or 6, no idea.", "Is it 5 or 6, no idea."),
        ("I didn't say Monday, I mean I said Tuesday.", "I didn't say Monday, I mean I said Tuesday."),
        ("We met in May, actually it was lovely.", "We met in May, actually it was lovely."),
        ("Ask Sarah, sorry to bother you.", "Ask Sarah, sorry to bother you."),
        ("Room 4, no 5 is free.", "Room 4, no 5 is free."),
        ("Add 2 eggs. No sugar.", "Add 2 eggs. No sugar."),
        ("I mean it.", "I mean it."),
        ("What do you mean, actually?", "What do you mean, actually?"),
        ("I'll be there at 6. Wait, 7.", "I'll be there at 6. Wait, 7."),
        ("Thanks John. Sorry, Jane.", "Thanks John. Sorry, Jane."),
        ("Thanks Sarah, sorry Mike couldn't make it.", "Thanks Sarah, sorry Mike couldn't make it."),
        ("I can do Friday, sorry Saturday is booked.", "I can do Friday, sorry Saturday is booked."),
        ("Meet Tuesday, actually Thursday at noon.", "Meet Thursday at noon."),
        ("Is it Monday? No, Tuesday.", "Is it Monday? No, Tuesday."),
        ("John, sorry, I didn't see you.", "John, sorry, I didn't see you."),
        ("Give it to Sam, no, he left.", "Give it to Sam, no, he left."),
        ("Meet at noon, actually 1.", "Meet at noon, actually 1."),
        ("We hired 3 people, actually.", "We hired 3 people, actually."),
        ("I'll call you tomorrow, actually let's talk now.", "I'll call you tomorrow, actually let's talk now."),
        ("The answer is no, wait, yes.", "The answer is no, wait, yes."),
        ("Ask John, I mean Jane to review it.", "Ask John, I mean Jane to review it."),
        ("I love Paris, actually London is nicer.", "I love Paris, actually London is nicer."),
        ("Um.", ""),
        // Round-1 review cases: each must stay as dictated, or come out exactly as shown.
        ("It isn't due Friday, actually Monday.", "It isn't due Friday, actually Monday."),
        ("Not on Tuesday, actually Thursday.", "Not on Tuesday, actually Thursday."),
        ("I can't do Friday, actually Monday.", "I can't do Friday, actually Monday."),
        ("Don't send it to John, actually Jane.", "Don't send it to John, actually Jane."),
        ("I haven't called John, I mean I called Jane.", "I haven't called John, I mean I called Jane."),
        ("I didn't say Monday, I mean I said Tuesday. Don't forget.", "I didn't say Monday, I mean I said Tuesday. Don't forget."),
        ("Tell Priya I'm not coming, sorry, I mean I'm running late. No worries.", "Tell Priya I'm not coming, sorry, I mean I'm running late. No worries."),
        ("I said no. Wait, I can explain.", "I said no. Wait, I can explain."),
        ("We need a refund, I mean we paid twice.", "We need a refund, I mean we paid twice."),
        ("Please don't scratch that rash.", "Please don't scratch that rash."),
        ("Don't scratch that itch.", "Don't scratch that itch."),
        ("Be careful not to scratch that table.", "Be careful not to scratch that table."),
        ("At 3:30, wait 10 minutes.", "At 3:30, wait 10 minutes."),
        ("I agree with Alice, sorry Bob, but she's right.", "I agree with Alice, sorry Bob, but she's right."),
        ("Order twenty five, actually six in total.", "Order twenty five, actually six in total."),
        ("Use a 5 mm drill bit.", "Use a 5 mm drill bit."),
        ("Print “um” exactly.", "Print “um” exactly."),
        ("Will Will attend?", "Will Will attend?"),
        ("Use https://example.org/report,?v=1 and, um, save it.", "Use https://example.org/report,?v=1 and save it."),
        ("Um, run e.g. git status.", "Run e.g. git status."),
        ("um,\u{200B} uh,", "um,\u{200B}"),
        ("Um uh.", ""),
        ("Um, ...", ""),
        ("We should, um, uh.", "We should."),
        ("We should, um, uh. Next.", "We should. Next."),
        ("At noon, no one answered.", "At noon, no one answered."),
        ("By 5, no one was there.", "By 5, no one was there."),
        ("She's the one no one expected.", "She's the one no one expected."),
        ("At 2, no two people agreed.", "At 2, no two people agreed."),
        ("Take 2, wait 4 hours.", "Take 2, wait 4 hours."),
        ("I can do 2, sorry 3 is booked.", "I can do 2, sorry 3 is booked."),
        ("We ordered 5, actually 2 never arrived.", "We ordered 5, actually 2 never arrived."),
        ("We ordered 5, actually 2 arrived.", "We ordered 5, actually 2 arrived."),
        ("In 2024, actually 50% agreed.", "In 2024, actually 50% agreed."),
        ("Page 12, sorry one second, I lost my place.", "Page 12, sorry one second, I lost my place."),
        ("Hi Sarah, sorry, I'm on my way.", "Hi Sarah, sorry, I'm on my way."),
        ("Ask John, sorry, I'm in a meeting.", "Ask John, sorry, I'm in a meeting."),
        ("Hi John, sorry, Sarah and I will be late.", "Hi John, sorry, Sarah and I will be late."),
        ("Hey Alex, sorry, Sam from accounting called.", "Hey Alex, sorry, Sam from accounting called."),
        ("I can do Friday, sorry, Saturday morning is booked.", "I can do Friday, sorry, Saturday morning is booked."),
        ("I love Paris, actually London in spring is nicer.", "I love Paris, actually London in spring is nicer."),
        ("We support macOS, actually Linux and Windows.", "We support macOS, actually Linux and Windows."),
        ("We may, actually, march to the park.", "We may, actually, march to the park."),
        ("Bring John, Sarah, wait, Mike, and Lisa.", "Bring John, Sarah, wait, Mike, and Lisa."),
        ("We should ship it, I mean we already tested everything.", "We should ship it, I mean we already tested everything."),
        ("I thought it went well, I mean I was nervous at first.", "I thought it went well, I mean I was nervous at first."),
        ("It works fine, I mean it takes a second to load.", "It works fine, I mean it takes a second to load."),
        ("I agree with the plan, I mean the timeline is tight.", "I agree with the plan, I mean the timeline is tight."),
        ("We should go to the beach. I mean, the weather is amazing.", "We should go to the beach. I mean, the weather is amazing."),
        ("I love this city. I mean, I grew up here.", "I love this city. I mean, I grew up here."),
        ("Did you see the game? I mean, the ending was wild.", "Did you see the game? I mean, the ending was wild."),
        ("You know what I mean, you saw it too.", "You know what I mean, you saw it too."),
        ("It is what I mean it to be.", "It is what I mean it to be."),
        ("We have a plan to make that a reality.", "We have a plan to make that a reality."),
        ("This is for you, can you make that for me?", "This is for you, can you make that for me?"),
        ("I want the red one, no wait, I mean the blue one.", "I want the red one, no wait, I mean the blue one."),
        ("What I told you, you can keep.", "What I told you, you can keep."),
        ("Once you're there, there is a door.", "Once you're there, there is a door."),
        ("Whatever you think of it, it works.", "Whatever you think of it, it works."),
        ("What it was, was a mistake.", "What it was, was a mistake."),
        ("If you can, can you send the link?", "If you can, can you send the link?"),
        ("She loved it; it was great.", "She loved it; it was great."),
        ("Log in in the morning.", "Log in in the morning."),
        ("Turn it on on Monday.", "Turn it on on Monday."),
        ("Will will call you.", "Will will call you."),
        ("If Will will sign it, we're done.", "If Will will sign it, we're done."),
        ("Use a 3.5 mm jack.", "Use a 3.5 mm jack."),
        ("He said \"Um, let's go.\"", "He said \"Um, let's go.\""),
        ("She said, \"I I think so.\"", "She said, \"I I think so.\""),
        ("Wait (uh, maybe) here.", "Wait (uh, maybe) here."),
        ("She asked \"Is it Monday?\" No, Tuesday.", "She asked \"Is it Monday?\" No, Tuesday."),
        ("He said \"2.\" Actually 3 people left.", "He said \"2.\" Actually 3 people left."),
        ("He said \"Okay.\" Uh. Let's go.", "He said \"Okay.\" Let's go."),
        ("We should, uh... go.", "We should... go."),
        ("Okay, uh", "Okay"),
        ("Um, check iPhone. iOS is ready.", "Check iPhone. iOS is ready."),
        ("Um, call Dr. van Dyke.", "Call Dr. van Dyke."),
        ("  Um, next.", "Next."),
        ("I like it, scratch that, I love it.", "I like it, scratch that, I love it."),
        ("Turn left, no wait, turn right.", "Turn right."),
        // Round-2 review cases.
        ("No, um, more people can join.", "No, more people can join."),
        ("You approve, uh? Hmm, um. I'll check.", "You approve? I'll check."),
        ("Um, 10 mW is enough.", "10 mW is enough."),
        ("Do not pay Alice, I mean pay Bob.", "Do not pay Alice, I mean pay Bob."),
        ("I can't meet Dr. Smith on Monday, actually Tuesday.", "I can't meet Dr. Smith on Monday, actually Tuesday."),
        ("Call Mom. Text Bob. Scratch that, call Bob instead.", "Call Mom. Call Bob instead."),
        ("Ship it to New York, actually Boston.", "Ship it to New York, actually Boston."),
        ("I emailed Alice, sorry, Bob, yours is next.", "I emailed Alice, sorry, Bob, yours is next."),
        ("Set the limit to minus five, actually six, not minus six.", "Set the limit to minus five, actually six, not minus six."),
        ("We need two and a half, actually three.", "We need two and a half, actually three."),
        ("I can meet Friday, actually Monday at noon is booked.", "I can meet Friday, actually Monday at noon is booked."),
        ("We hired 10, actually 3 quit.", "We hired 10, actually 3 quit."),
        ("If you have an itch, scratch that itch.", "If you have an itch, scratch that itch."),
        ("Press 1, no, wait 2 seconds.", "Press 1, no, wait 2 seconds."),
        ("We need clean water, I mean we need food too.", "We need clean water, I mean we need food too."),
        ("Type ‘say um’ exactly.", "Type ‘say um’ exactly."),
        ("Is option A a good choice?", "Is option A a good choice?"),
        ("Who am I, I wonder?", "Who am I, I wonder?"),
        ("Use a 10 um filter.", "Use a 10 um filter."),
        ("Use -er for comparatives.", "Use -er for comparatives."),
        ("Send it to John, scratch that, Jane.", "Send it to John, scratch that, Jane."),
        ("We need 10, scratch that, 12 chairs.", "We need 10, scratch that, 12 chairs."),
        ("Please don't buy milk, scratch that, eggs.", "Please don't buy milk, scratch that, eggs."),
        ("Don't touch the paint. Scratch that, and you'll ruin the finish.", "Don't touch the paint. Scratch that, and you'll ruin the finish."),
        ("Call Dr. Smith. Scratch that, send an email.", "Send an email."),
        ("Um, uh. Next.", "Next."),
        ("Okay. Um, uh. Next.", "Okay. Next."),
        ("We should, uh. Um, next.", "We should. Next."),
        ("Um, 3 people came.", "3 people came."),
        ("2, I mean 3 people.", "3 people."),
        ("Um, iPhone is ready.", "iPhone is ready."),
        ("I don't want the red one, I mean the blue one.", "I don't want the red one, I mean the blue one."),
        ("Not the red one, I mean the blue one.", "Not the red one, I mean the blue one."),
        ("Don't invite Sam, no wait, invite Alex.", "Don't invite Sam, no wait, invite Alex."),
        ("I'm free today, sorry, tomorrow at 3 doesn't work.", "I'm free today, sorry, tomorrow at 3 doesn't work."),
        ("I can do Friday, actually, Saturday, I can't.", "I can do Friday, actually, Saturday, I can't."),
        ("I agree with Alice, sorry, Bob, but she's right.", "I agree with Alice, sorry, Bob, but she's right."),
        ("We chose Paris, sorry, Rome, maybe next year.", "We chose Paris, sorry, Rome, maybe next year."),
        ("I can do Monday, actually, Tuesday, too.", "I can do Monday, actually, Tuesday, too."),
        ("I can do Friday, sorry, Saturday at 3 is booked.", "I can do Friday, sorry, Saturday at 3 is booked."),
        ("Ask John, I mean Jane from accounting called.", "Ask John, I mean Jane from accounting called."),
        ("Page 12, sorry, one second, I lost my place.", "Page 12, sorry, one second, I lost my place."),
        ("We hired 5, actually 2 quit.", "We hired 5, actually 2 quit."),
        ("Try 4, no, 5 fails.", "Try 4, no, 5 fails."),
        ("Meet at noon, actually 1:00 works for me.", "Meet at noon, actually 1:00 works for me."),
        ("On page 5, actually 2 typos.", "On page 5, actually 2 typos."),
        ("In 2024, actually 3 teams.", "In 2024, actually 3 teams."),
        ("Send it to John Smith, actually Jane.", "Send it to John Smith, actually Jane."),
        ("Fly to New York, actually Boston.", "Fly to New York, actually Boston."),
        ("I'll take the red one, actually 2.", "I'll take the red one, actually 2."),
        ("Take the first one, actually half.", "Take the first one, actually half."),
        ("It takes two and a half, actually three hours.", "It takes two and a half, actually three hours."),
        ("Order one hundred and five, actually ten.", "Order one hundred and five, actually ten."),
        ("I'll help you, I mean I'll call them.", "I'll help you, I mean I'll call them."),
        ("That's a great idea, I mean that's really smart.", "That's a great idea, I mean that's really smart."),
        ("We need a refund, I mean we paid a lot.", "We need a refund, I mean we paid a lot."),
        ("It is broken, I mean it is urgent.", "It is broken, I mean it is urgent."),
        ("Keep the receipt, I mean keep it, in case we return it.", "Keep the receipt, I mean keep it, in case we return it."),
        ("I saw John, I mean I saw him, obviously, at the store.", "I saw John, I mean I saw him, obviously, at the store."),
        ("Send An an email.", "Send An an email."),
        ("He got an A, a B, and a C.", "He got an A, a B, and a C."),
        ("Give A a try.", "Give A a try."),
        ("Between you and I, I wouldn't do it.", "Between you and I, I wouldn't do it."),
        ("Add -er to make it comparative.", "Add -er to make it comparative."),
        ("First line.\nUm, second line.", "First line.\nSecond line."),
        ("It removes words you take back (\"2, actually 3\", \"scratch that\"), on your Mac.", "It removes words you take back (\"2, actually 3\", \"scratch that\"), on your Mac."),
        ("He said \"um\" a lot.", "He said \"um\" a lot."),
        ("Um um um.", ""),
        ("Thanks, Mom, sorry Dad.", "Thanks, Mom, sorry Dad."),
        ("It's 3.5, actually 4 meters.", "It's 4 meters."),
        ("Send $1,000, actually $1,200.", "Send $1,200."),
        ("Call me at 5, no, 6, no, 7.", "Call me at 7."),
        ("My name is Ann, sorry, Anne.", "My name is Ann, sorry, Anne."),
        ("I can't, I mean I can.", "I can't, I mean I can."),
        ("Meet at 3:30, actually 4:15.", "Meet at 4:15."),
        ("Is it Tuesday, actually?", "Is it Tuesday, actually?"),
        ("Hello. Scratch that, hi.", "Hi."),
        ("Hello. Scratch that. Hi.", "Hi."),
        ("Do not send it. Scratch that, send it.", "Do not send it. Scratch that, send it."),
        ("Call May, actually June.", "Call May, actually June."),
        ("Thanks April, sorry, May.", "Thanks April, sorry, May."),
        ("Set it to -5, actually 6.", "Set it to -5, actually 6."),
        ("The board is 12\" wide. Um, send it.", "The board is 12\" wide. Send it."),
        ("Meet at 5 p.m. Bring tea. Scratch that, bring coffee.", "Meet at 5 p.m. Bring coffee."),
        ("Meet at 5 p.m. on Tuesday. Scratch that, on Wednesday.", "On Wednesday."),
        ("Send it to the U.S. Embassy. Scratch that, send it to Paris.", "Send it to Paris."),
        ("Call May, actually June. 5 people came.", "Call May, actually June. 5 people came."),
        ("", ""),
    ]

    func testAcceptanceSet() {
        var failures: [String] = []
        for (input, expected) in Self.cases {
            let got = SpokenCleanup.clean(input).text
            if got != expected { failures.append("IN:  \(input)\nGOT: \(got)\nWANT: \(expected)") }
        }
        XCTAssert(failures.isEmpty, "\n" + failures.joined(separator: "\n\n"))
    }

    func testOnlyDeletes() {
        for (input, _) in Self.cases {
            let out = SpokenCleanup.clean(input).text
            let inWords = input.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" }).map(String.init)
            var i = 0
            for w in out.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" }).map(String.init) {
                while i < inWords.count && inWords[i] != w { i += 1 }
                XCTAssertLessThan(i, inWords.count, "added a word in: \(input) → \(out)"); i += 1
            }
        }
    }

    func testUnchangedTextIsReturnedExactly() {
        let text = "  Spacing,  stays   as dictated when nothing changes.  "
        XCTAssertEqual(SpokenCleanup.clean(text).text, text)
        XCTAssertFalse(SpokenCleanup.clean(text).changed)
    }
}

final class FinishedWordsTests: XCTestCase {
    func testOffLeavesWordsAsTheDictionaryMakesThem() {
        let result = DictionaryResult.finished("Um, so we ship Friday.", cleanup: false, matcher: .empty)
        XCTAssertEqual(result.text, "Um, so we ship Friday.")
        XCTAssertFalse(result.changed)
    }

    func testOnKeepsTheRawOriginalAndListsRemovals() {
        let result = DictionaryResult.finished("Um, so we ship Friday, actually Monday.", cleanup: true, matcher: .empty)
        XCTAssertEqual(result.text, "So we ship Monday.")
        XCTAssertEqual(result.original, "Um, so we ship Friday, actually Monday.")
        XCTAssertEqual(result.changes.filter(\.isCleanup).count, 2)
        XCTAssertTrue(result.changed)
    }

    func testCleanupThenDictionaryKeepsTheRawOriginal() {
        let matcher = DictionaryMatcher(PersonalDictionary(entries: [DictionaryEntry(heardAs: ["gira"], writeAs: "Jira", created: Date())]))
        let result = DictionaryResult.finished("Um, move the gira ticket to Friday, actually Monday.", cleanup: true, matcher: matcher)
        XCTAssertEqual(result.text, "Move the Jira ticket to Monday.")
        XCTAssertEqual(result.original, "Um, move the gira ticket to Friday, actually Monday.")
        XCTAssertEqual(result.changes.filter(\.isCleanup).count, 2)
        XCTAssertEqual(result.changes.filter { !$0.isCleanup }.map(\.written), ["Jira"])
        // Corrections are listed first, so the summary shows them.
        XCTAssertEqual(result.changes.first?.transcribed, "Friday, actually")
    }

    func testUnfinishedRecordingNeverCorrectsItsLastWords() {
        XCTAssertEqual(SpokenCleanup.clean("I can meet Friday, actually Monday", complete: false).text, "I can meet Friday, actually Monday")
        // A chain cut off at the end proves nothing either: the last correction may not be finished.
        XCTAssertEqual(SpokenCleanup.clean("I can meet Friday, actually Monday, I mean", complete: false).text,
                       "I can meet Friday, actually Monday, I mean")
        XCTAssertEqual(SpokenCleanup.clean("I can meet Friday, actually Monday", complete: true).text, "I can meet Monday")
        XCTAssertEqual(SpokenCleanup.clean("Send the file. Scratch that, wait", complete: false).text, "Send the file. Scratch that, wait")
        XCTAssertEqual(SpokenCleanup.clean("Do not send it. Scratch that, send", complete: false).text, "Do not send it. Scratch that, send")
    }

    func testNothingToCleanIsUnchanged() {
        let result = DictionaryResult.finished("We ship Monday.", cleanup: true, matcher: .empty)
        XCTAssertEqual(result.text, "We ship Monday.")
        XCTAssertFalse(result.changed)
    }
}
