//
//  MailParser.swift
//  Mail Summary
//
//  Uses AppleScript to read Mail.app directly (better than SQLite parsing)
//  Created by Jordan Koch on 2026-01-22
//

import Foundation
import AppKit

/// Reads Mail.app using AppleScript (official API)
/// Hybrid approach: Fast metadata loading + on-demand body fetching
class MailParser {

    /// Load email metadata in batches (fast, no bodies)
    /// This loads subject, sender, date, messageId for up to 500 emails in ~5 seconds
    /// OPTIMIZED: Increased batch size to 100 for fewer AppleScript calls
    func parseEmails(limit: Int = 500, batchSize: Int = 100) async -> [Email] {
        #if DEBUG
        print("📧 Loading email metadata from Mail.app (batched)...")
        #endif

        // Check if Mail.app is running
        if !isMailAppRunning() {
            #if DEBUG
            print("⚠️ Mail.app is not running. Using sample data.")
            print("💡 Open Mail.app first, then click 'Scan Now' in Mail Summary")
            #endif
            return sampleEmails()
        }

        var allEmails: [Email] = []
        let totalBatches = (limit + batchSize - 1) / batchSize

        for batchIndex in 0..<totalBatches {
            let offset = batchIndex * batchSize
            let batchLimit = min(batchSize, limit - offset)

            #if DEBUG
            print("📦 Loading batch \(batchIndex + 1)/\(totalBatches) (emails \(offset + 1)-\(offset + batchLimit))...")
            #endif

            let batchEmails = await loadMetadataBatch(offset: offset, limit: batchLimit, startId: offset)
            allEmails.append(contentsOf: batchEmails)

            // Stop if we got fewer emails than requested (no more emails)
            if batchEmails.count < batchLimit {
                #if DEBUG
                print("✅ Loaded all available emails (\(allEmails.count) total)")
                #endif
                break
            }
        }

        if allEmails.isEmpty {
            #if DEBUG
            print("⚠️ No emails found. Using sample data.")
            #endif
            return sampleEmails()
        }

        #if DEBUG
        print("✅ Loaded \(allEmails.count) email metadata records from Mail.app")
        #endif
        return allEmails
    }

    /// Load a single batch of email metadata (no bodies)
    private func loadMetadataBatch(offset: Int, limit: Int, startId: Int) async -> [Email] {
        // AppleScript to get metadata only - very fast, no body content
        let script = """
        tell application "Mail"
            set allMessages to {}
            set unreadMsgs to (messages of inbox whose read status is false)
            set msgCount to count of unreadMsgs
            set startIndex to \(offset + 1)
            set endIndex to startIndex + \(limit) - 1
            if endIndex > msgCount then set endIndex to msgCount

            repeat with i from startIndex to endIndex
                set msg to item i of unreadMsgs
                try
                    set msgId to id of msg as string
                    set subj to subject of msg
                    set sndr to sender of msg
                    set rcvd to (date received of msg) as string
                    set isReadStatus to read status of msg
                    -- No body content = very fast
                    set msgData to msgId & "|" & subj & "|" & sndr & "|" & rcvd & "|" & isReadStatus
                    set end of allMessages to msgData
                end try
            end repeat

            set AppleScript's text item delimiters to "|||"
            set output to allMessages as string
            return output
        end tell
        """

        return await withCheckedContinuation { continuation in
            Task.detached {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", script]

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe

                // Timeout after 10 seconds per batch (metadata is fast)
                let timeoutSeconds: TimeInterval = 10
                // Timed out = terminated by the timeout task below (SIGTERM → .uncaughtSignal).

                do {
                    try process.run()

                    // Start timeout timer
                    Task.detached {
                        try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                        if process.isRunning {
                            #if DEBUG
                            print("⏱️ Batch timed out after \(timeoutSeconds)s - terminating...")
                            #endif
                            process.terminate()
                        }
                    }

                    process.waitUntilExit()

                    if process.terminationReason == .uncaughtSignal {
                        #if DEBUG
                        print("❌ Batch timed out.")
                        #endif
                        continuation.resume(returning: [])
                        return
                    }

                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    guard let output = String(data: data, encoding: .utf8), !output.isEmpty else {
                        #if DEBUG
                        print("❌ Batch returned no data")
                        #endif
                        continuation.resume(returning: [])
                        return
                    }

                    // Parse batch output
                    let emails = self.parseMetadataOutput(output, startId: startId)
                    continuation.resume(returning: emails)

                } catch {
                    #if DEBUG
                    print("❌ Batch error: \(error)")
                    #endif
                    continuation.resume(returning: [])
                }
            }
        }
    }

    /// Load email body on-demand for a specific message
    func loadEmailBody(messageId: String) async -> String? {
        #if DEBUG
        print("📄 Loading body for message ID: \(messageId)...")
        #endif

        if !isMailAppRunning() {
            return nil
        }

        let script = """
        tell application "Mail"
            try
                set msg to first message whose id is \(messageId)
                set msgBody to content of msg as string
                return msgBody
            on error errMsg
                return "ERROR: " & errMsg
            end try
        end tell
        """

        return await withCheckedContinuation { continuation in
            Task.detached {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", script]

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe

                // Timeout after 5 seconds for single email body
                let timeoutSeconds: TimeInterval = 5
                // Timed out = terminated by the timeout task below (SIGTERM → .uncaughtSignal).

                do {
                    try process.run()

                    Task.detached {
                        try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                        if process.isRunning {
                            process.terminate()
                        }
                    }

                    process.waitUntilExit()

                    if process.terminationReason == .uncaughtSignal {
                        #if DEBUG
                        print("⏱️ Body load timed out")
                        #endif
                        continuation.resume(returning: nil)
                        return
                    }

                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    guard let output = String(data: data, encoding: .utf8), !output.isEmpty else {
                        continuation.resume(returning: nil)
                        return
                    }

                    // Check for AppleScript errors
                    if output.hasPrefix("ERROR:") {
                        #if DEBUG
                        print("❌ AppleScript error: \(output)")
                        #endif
                        continuation.resume(returning: nil)
                        return
                    }

                    #if DEBUG
                    print("✅ Loaded body (\(output.count) chars)")
                    #endif
                    continuation.resume(returning: output)

                } catch {
                    #if DEBUG
                    print("❌ Body load error: \(error)")
                    #endif
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Demo mode (MAILSUMMARY_DEMO=1): never touch Mail.app; every scan returns the synthetic sample inbox.
    static var isDemoMode: Bool { ProcessInfo.processInfo.environment["MAILSUMMARY_DEMO"] == "1" }

    private func isMailAppRunning() -> Bool {
        if Self.isDemoMode { return false }
        let workspace = NSWorkspace.shared
        let runningApps = workspace.runningApplications
        return runningApps.contains { $0.bundleIdentifier == "com.apple.mail" }
    }

    /// Parse metadata output from AppleScript
    /// Format: messageId|subject|sender|date|isRead
    private func parseMetadataOutput(_ output: String, startId: Int) -> [Email] {
        var emails: [Email] = []

        // Split by delimiter (|||)
        let messages = output.components(separatedBy: "|||").filter { !$0.isEmpty }

        for (index, messageString) in messages.enumerated() {
            // Each message is pipe-delimited: messageId|subject|sender|date|isRead
            let parts = messageString.components(separatedBy: "|")
            guard parts.count >= 5 else {
                #if DEBUG
                print("⚠️ Skipping malformed message: \(parts.count) parts")
                #endif
                continue
            }

            let messageId = parts[0].trimmingCharacters(in: .whitespaces)
            let subject = parts[1].trimmingCharacters(in: .whitespaces)
            let sender = parts[2].trimmingCharacters(in: .whitespaces)
            let dateString = parts[3].trimmingCharacters(in: .whitespaces)
            let isReadString = parts[4].trimmingCharacters(in: .whitespaces)

            // Parse date
            let dateFormatter = DateFormatter()
            dateFormatter.dateFormat = "EEEE, MMMM d, yyyy 'at' h:mm:ss a"
            let date = dateFormatter.date(from: dateString) ?? Date()

            // Parse read status
            let isRead = isReadString.lowercased() == "true"

            // Extract email address from sender (format: "Name <email@domain.com>")
            var senderEmail = sender
            var senderName = sender
            if let emailStart = sender.firstIndex(of: "<"), let emailEnd = sender.firstIndex(of: ">") {
                senderEmail = String(sender[emailStart...emailEnd]).replacingOccurrences(of: "<", with: "").replacingOccurrences(of: ">", with: "")
                senderName = String(sender[..<emailStart]).trimmingCharacters(in: .whitespaces)
            }

            let email = Email(
                id: startId + index,
                messageId: messageId,
                subject: subject,
                sender: senderName,
                senderEmail: senderEmail,
                dateReceived: date,
                body: nil,  // Body loaded on-demand
                isRead: isRead,
                category: nil, // Will be categorized by AI
                priority: nil, // Will be scored by AI
                aiSummary: nil,
                actions: [],
                senderReputation: nil
            )

            emails.append(email)
        }

        return emails
    }

    /// Sample emails (synthetic, example.com) used when Mail.app is not running and in demo mode
    private func sampleEmails() -> [Email] {
        return [
            Email(id: 1, messageId: "demo-1", subject: "Invoice 2291 due Friday", sender: "Northwind Billing", senderEmail: "billing@northwind.example.com", dateReceived: Date().addingTimeInterval(-1080), body: "Invoice 2291 for $1,240.00 is due this Friday. Pay online or reply with questions.", isRead: false, category: .bills, priority: 8, aiSummary: nil, actions: [], senderReputation: 0.8, isSnoozed: false, snoozeUntil: nil, hasReminder: false, reminderDate: nil, matchedFields: []),
            Email(id: 2, messageId: "demo-2", subject: "Release review moved to 2pm tomorrow", sender: "Ava Chen", senderEmail: "ava.chen@northwind.example.com", dateReceived: Date().addingTimeInterval(-3600), body: "The release review moves to 2pm tomorrow. Please bring the test results and the rollout checklist.", isRead: false, category: .work, priority: 9, aiSummary: nil, actions: [], senderReputation: 0.8, isSnoozed: false, snoozeUntil: nil, hasReminder: false, reminderDate: nil, matchedFields: []),
            Email(id: 3, messageId: "demo-3", subject: "Your order has shipped", sender: "Contoso Store", senderEmail: "orders@contoso.example.com", dateReceived: Date().addingTimeInterval(-7200), body: "Order 48213 (two desk lamps) has shipped and should arrive Thursday.", isRead: false, category: .orders, priority: 6, aiSummary: nil, actions: [], senderReputation: 0.8, isSnoozed: false, snoozeUntil: nil, hasReminder: false, reminderDate: nil, matchedFields: []),
            Email(id: 4, messageId: "demo-4", subject: "Action needed: approve Q3 hardware budget", sender: "Marco Ruiz", senderEmail: "marco.ruiz@northwind.example.com", dateReceived: Date().addingTimeInterval(-10800), body: "Can you approve the Q3 hardware budget by Wednesday? The vendor quote expires Thursday.", isRead: false, category: .work, priority: 9, aiSummary: nil, actions: [], senderReputation: 0.8, isSnoozed: false, snoozeUntil: nil, hasReminder: false, reminderDate: nil, matchedFields: []),
            Email(id: 5, messageId: "demo-5", subject: "Weekend hiking plans", sender: "Sam Patel", senderEmail: "sam@friends.example.com", dateReceived: Date().addingTimeInterval(-18000), body: "Still up for the lake trail on Saturday? I can drive if you bring the snacks.", isRead: true, category: .personal, priority: 5, aiSummary: nil, actions: [], senderReputation: 0.8, isSnoozed: false, snoozeUntil: nil, hasReminder: false, reminderDate: nil, matchedFields: []),
            Email(id: 6, messageId: "demo-6", subject: "40% off everything this weekend", sender: "Fabrikam Outlet", senderEmail: "deals@fabrikam.example.com", dateReceived: Date().addingTimeInterval(-21600), body: "Our biggest sale of the season: 40% off everything until Sunday night.", isRead: true, category: .marketing, priority: 2, aiSummary: nil, actions: [], senderReputation: 0.8, isSnoozed: false, snoozeUntil: nil, hasReminder: false, reminderDate: nil, matchedFields: []),
            Email(id: 7, messageId: "demo-7", subject: "This week in Swift", sender: "Swift Weekly", senderEmail: "newsletter@swiftweekly.example.com", dateReceived: Date().addingTimeInterval(-28800), body: "Concurrency tips, a SwiftUI layout deep dive and five new open source packages.", isRead: true, category: .newsletters, priority: 3, aiSummary: nil, actions: [], senderReputation: 0.8, isSnoozed: false, snoozeUntil: nil, hasReminder: false, reminderDate: nil, matchedFields: []),
            Email(id: 8, messageId: "demo-8", subject: "Water bill statement ready", sender: "City Utilities", senderEmail: "statements@utilities.example.com", dateReceived: Date().addingTimeInterval(-36000), body: "Your water bill of $48.20 is ready. Autopay will run on the 15th.", isRead: true, category: .bills, priority: 6, aiSummary: nil, actions: [], senderReputation: 0.8, isSnoozed: false, snoozeUntil: nil, hasReminder: false, reminderDate: nil, matchedFields: []),
            Email(id: 9, messageId: "demo-9", subject: "Lena commented on your photo", sender: "Photo Circle", senderEmail: "notify@photocircle.example.com", dateReceived: Date().addingTimeInterval(-43200), body: "Lena Novak commented: Great shot of the harbor!", isRead: true, category: .social, priority: 3, aiSummary: nil, actions: [], senderReputation: 0.8, isSnoozed: false, snoozeUntil: nil, hasReminder: false, reminderDate: nil, matchedFields: []),
            Email(id: 10, messageId: "demo-10", subject: "Incident review notes", sender: "Priya Shah", senderEmail: "priya.shah@northwind.example.com", dateReceived: Date().addingTimeInterval(-72000), body: "Notes from the incident review are attached. Two follow-up actions are assigned to you, due Monday.", isRead: false, category: .work, priority: 8, aiSummary: nil, actions: [], senderReputation: 0.8, isSnoozed: false, snoozeUntil: nil, hasReminder: false, reminderDate: nil, matchedFields: []),
            Email(id: 11, messageId: "demo-11", subject: "You have won a prize!!!", sender: "Prize Center", senderEmail: "winner@prize-claims.example.net", dateReceived: Date().addingTimeInterval(-79200), body: "Click now to claim your prize. Offer expires in one hour.", isRead: true, category: .spam, priority: 1, aiSummary: nil, actions: [], senderReputation: 0.8, isSnoozed: false, snoozeUntil: nil, hasReminder: false, reminderDate: nil, matchedFields: []),
            Email(id: 12, messageId: "demo-12", subject: "Dentist reminder: Thursday 9am", sender: "Bright Smile Dental", senderEmail: "front-desk@brightsmile.example.com", dateReceived: Date().addingTimeInterval(-93600), body: "A reminder of your appointment on Thursday at 9am. Reply C to confirm.", isRead: false, category: .personal, priority: 7, aiSummary: nil, actions: [], senderReputation: 0.8, isSnoozed: false, snoozeUntil: nil, hasReminder: false, reminderDate: nil, matchedFields: []),
            Email(id: 13, messageId: "demo-13", subject: "Package delivery attempt", sender: "Contoso Store", senderEmail: "orders@contoso.example.com", dateReceived: Date().addingTimeInterval(-108000), body: "We tried to deliver order 48107. It is waiting at the pickup counter.", isRead: true, category: .orders, priority: 5, aiSummary: nil, actions: [], senderReputation: 0.8, isSnoozed: false, snoozeUntil: nil, hasReminder: false, reminderDate: nil, matchedFields: []),
            Email(id: 14, messageId: "demo-14", subject: "Team lunch on Friday", sender: "Jonah Lee", senderEmail: "jonah.lee@northwind.example.com", dateReceived: Date().addingTimeInterval(-129600), body: "Team lunch Friday at noon to celebrate the launch. Reply with your pick: tacos or ramen.", isRead: true, category: .work, priority: 4, aiSummary: nil, actions: [], senderReputation: 0.8, isSnoozed: false, snoozeUntil: nil, hasReminder: false, reminderDate: nil, matchedFields: [])
        ]
    }
}

