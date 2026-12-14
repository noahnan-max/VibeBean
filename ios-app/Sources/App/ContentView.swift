import SwiftUI

struct ContentView: View {
    let vm: WorkspaceViewModel

    var body: some View {
        AppShell(vm: vm)
    }
}
