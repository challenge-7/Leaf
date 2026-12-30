//
//  LeafApp.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//

import SwiftUI
import CloudKit

@main
struct LeafApp: App {
    
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            AppRootView()
                .task {
                    let container = CKContainer.default()
                    print("Bundle:", Bundle.main.bundleIdentifier ?? "-")
                    print("Container:", container.containerIdentifier ?? "-")
                    do {
                        print("Status:", try await container.accountStatus().rawValue) // 1 = ok
                        print("User:", try await container.userRecordID().recordName)
                    } catch {
                        print("Erro:", error)
                    }
                }
        }
    }
}
