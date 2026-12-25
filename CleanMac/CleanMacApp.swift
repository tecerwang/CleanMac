//
//  CleanMacApp.swift
//  CleanMac
//
//  Created by wangyq on 2026/8/10.
//

import SwiftUI

@main
struct CleanMacApp: App {
    @StateObject private var scanner = ScannerViewModel()
    @StateObject private var reports = OverviewReportViewModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: scanner, reports: reports)
        }
        .defaultSize(width: 1_180, height: 760)
        .commands { CleanMacCommands() }
    }
}
