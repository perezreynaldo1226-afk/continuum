import SwiftUI
import UIKit

// Standalone simulator-only design lab. No account, signing, notifications, disk, or network operations.
private let settingsTint = Color(red:0.05,green:0.55,blue:0.55)
private enum Topic: String, CaseIterable, Identifiable {
    case account, renewal, appearance, storage, privacy, advanced, about
    var id: String { rawValue }
    var title: String {
        switch self {
        case .account: return "Apple Account"
        case .renewal: return "Renewal"
        case .appearance: return "Library & Appearance"
        case .storage: return "Storage & Backups"
        case .privacy: return "Privacy & Permissions"
        case .advanced: return "Advanced"
        case .about: return "About Continuum"
        }
    }
    var subtitle: String {
        switch self {
        case .account: return "Account and signing preferences"
        case .renewal: return "Methods, schedule and reminders"
        case .appearance: return "Layout, pins and display"
        case .storage: return "Manage app data and backups"
        case .privacy: return "Permissions and sharing choices"
        case .advanced: return "Technical details and diagnostics"
        case .about: return "Guides, version and open-source credits"
        }
    }
    var symbol: String {
        switch self {
        case .account: return "person.crop.circle"
        case .renewal: return "arrow.clockwise"
        case .appearance: return "square.grid.2x2"
        case .storage: return "externaldrive"
        case .privacy: return "lock.shield"
        case .advanced: return "slider.horizontal.3"
        case .about: return "info.circle"
        }
    }
    var keywords: String {
        switch self {
        case .account: return "apple id certificate signing revoke switch sign out"
        case .renewal: return "automatic renew schedule notification reminders wifi mac"
        case .appearance: return "grid list shelf icons app icon color pinned search compact accessibility theme collection"
        case .storage: return "backup restore delete space files data"
        case .privacy: return "permission network device sharing"
        case .advanced: return "diagnostic export report developer signing technical pairing connection"
        case .about: return "version licenses credits help guide tutorial livecontainer sidestore baristore"
        }
    }
}
enum SettingsLayoutChoice: String, CaseIterable, Identifiable {
    case grid = "Grid", list = "List", shelf = "Shelf"
    var id: String { rawValue }
}
struct SettingsPreferences {
    var layout = SettingsLayoutChoice.grid
    var appIcon = "White"
    var showNames = true
    var autoRequested = false
    var remindersRequested = true
    var method = "Automatic selection"
    var leadTime = "1 day before"
}
struct SettingsStudy: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let advancedDestination: AnyView?
    private let sharedPreferences: Binding<SettingsPreferences>?
    init(advancedDestination: AnyView? = nil, preferences: Binding<SettingsPreferences>? = nil) {
        self.advancedDestination = advancedDestination
        self.sharedPreferences = preferences
    }
    #if CONTINUUM_INTEGRATED
    @EnvironmentObject private var world: ContinuumWorld
    @State private var showFocusedIcon = false
    private func receiveFocus() {
        guard world.tab == .settings, world.focus == .appIcon else { return }
        showFocusedIcon = true
        world.settle()
    }
    #endif
    @State private var query = ""
    @State private var localPreferences = SettingsPreferences()
    private var preferenceBinding: Binding<SettingsPreferences> { sharedPreferences ?? $localPreferences }
    @State private var showGuide = false
    private var directIconSearch: Bool { let q = query.trimmingCharacters(in:.whitespacesAndNewlines).lowercased(); return ["icon","icons","app icon"].contains(q) }
    private var matches: [Topic] {
        let term = query.trimmingCharacters(in:.whitespacesAndNewlines)
        return Topic.allCases.filter { term.isEmpty || ($0.title+" "+$0.subtitle+" "+$0.keywords).localizedCaseInsensitiveContains(term) }
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:20) {
                    HStack {
                        Text("Settings").font(.system(.largeTitle,design:.rounded).weight(.bold)).accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button { showGuide = true } label: {
                            Image(systemName:"info.circle").font(.title3).frame(minWidth:44,minHeight:44)
                        }.accessibilityLabel("How settings work")
                    }
                    HStack {
                        Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search settings",text:$query).autocorrectionDisabled()
                        if !query.isEmpty { Button { query = "" } label: { Image(systemName:"xmark.circle.fill") }.accessibilityLabel("Clear search") }
                    }.padding(12).background(Color(.secondarySystemBackground),in:RoundedRectangle(cornerRadius:15))
                    if query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                        grouped([.account,.renewal,.appearance])
                        grouped([.storage,.privacy,.advanced])
                        grouped([.about])
                    } else if directIconSearch { 
                        NavigationLink { IconPicker(selection:preferenceBinding.appIcon) } label: {
                            VStack(alignment:.leading,spacing:4) { Text("App Icon").font(.headline); Text("Library & Appearance › App Icon").font(.caption).foregroundStyle(.secondary) }.frame(maxWidth:.infinity,alignment:.leading).padding(16).background(Color(.secondarySystemBackground),in:RoundedRectangle(cornerRadius:16))
                        }.buttonStyle(.plain)
                        grouped(matches)
                    } else if matches.isEmpty {
                        Text("No matching settings").foregroundStyle(.secondary).padding(.vertical,24)
                    } else {
                        grouped(matches)
                    }
                    Text("Design preview · preferences are simulated").font(.caption).foregroundStyle(.secondary)
                }.padding(20).frame(maxWidth:660)
            }.navigationBarHidden(true)
            .navigationDestination(for:Topic.self) { topic in
                if topic == .advanced, let advancedDestination { advancedDestination }
                else { TopicDetail(topic:topic,preferences:preferenceBinding) }
            }
            .sheet(isPresented:$showGuide) { SettingsGuide() }
            #if CONTINUUM_INTEGRATED
            .onAppear { receiveFocus() }
            .onChange(of:world.focus) { _,_ in receiveFocus() }
            .onChange(of:world.tab) { _,_ in receiveFocus() }
            .sheet(isPresented:$showFocusedIcon) { NavigationStack { IconPicker(selection:preferenceBinding.appIcon).toolbar { ToolbarItem(placement:.confirmationAction) { Button("Done") { showFocusedIcon = false } } } } }
            #endif
        }.tint(settingsTint)
    }
    private func grouped(_ topics:[Topic]) -> some View {
        VStack(spacing:0) {
            ForEach(topics) { topic in
                NavigationLink(value:topic) {
                    HStack(spacing:12) {
                        Image(systemName:topic.symbol)
                            .font(.system(size:20,weight:.medium))
                            .foregroundStyle(settingsTint)
                            .frame(width:40,height:40)
                            .background(settingsTint.opacity(0.11),in:RoundedRectangle(cornerRadius:12))
                            .accessibilityHidden(true)
                        VStack(alignment:.leading,spacing:4) {
                            Text(topic.title).font(.headline).foregroundStyle(.primary)
                            if !dynamicTypeSize.isAccessibilitySize { Text(topic.subtitle).font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer(minLength:8)
                        Image(systemName:"chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }.padding(13).frame(minHeight:68)
                }.buttonStyle(.plain)
                if topic != topics.last { Divider().padding(.leading,65) }
            }
        }.background(Color(.secondarySystemBackground),in:RoundedRectangle(cornerRadius:20))
    }
}
private struct TopicDetail: View {
    #if CONTINUUM_INTEGRATED
    @EnvironmentObject private var world: ContinuumWorld
    #endif
    let topic: Topic
    @Binding var preferences: SettingsPreferences
    @State private var showGuide = false
    @State private var actionReview: String?
    var body: some View {
        List {
            switch topic {
            case .account:
                Section {
                    LabeledContent("Apple account",value:"Demo account")
                    #if CONTINUUM_INTEGRATED
                    LabeledContent("Signing account",value:world.certificate.kind)
                    #endif
                    Text("No Apple account is connected to this study.").font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    plannedAction("Switch account")
                    NavigationLink("Certificates") { certificatesPage }
                } header: { Text("Account changes") } footer: {
                    Text("Changes require a separately validated plan, consequences and explicit confirmation. None can be performed here.")
                }
                Section { Button("Sign out",role:.destructive) { actionReview = "Sign out" } }
            case .renewal:
                Section("Preferences") {
                    Toggle("Renew automatically when possible",isOn:$preferences.autoRequested)
                    Picker("Preferred method",selection:$preferences.method) {
                        ForEach(["Automatic selection","On-device first","Mac assistance if available"],id:\.self) { Text($0).tag($0) }
                    }
                    Text("A preference doesn't enable an unavailable method. Activity shows actual renewal availability and recovery.").font(.footnote).foregroundStyle(.secondary)
                }
                Section("Reminders") {
                    Toggle("Request reminders",isOn:$preferences.remindersRequested)
                    Picker("Remind me",selection:$preferences.leadTime) {
                        ForEach(["1 day before","2 days before","3 days before"],id:\.self) { Text($0).tag($0) }
                    }.disabled(!preferences.remindersRequested)
                    Text("Preview only. No schedules or notification permissions are changed.").font(.footnote).foregroundStyle(.secondary)
                }
            case .appearance:
                Section("App Icon") {
                    NavigationLink { IconPicker(selection:$preferences.appIcon) } label: {
                        HStack(spacing:12) {
                            IconArt(name:preferences.appIcon,size:48)
                            Text("App Icon")
                            Spacer()
                            Text(preferences.appIcon).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Layout") {
                    Picker("App layout",selection:$preferences.layout) {
                        ForEach(SettingsLayoutChoice.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                    LayoutPreview(layout:preferences.layout,names:preferences.showNames)
                    Toggle("Show names below icons",isOn:$preferences.showNames).disabled(preferences.layout == .list)
                }
                Section("Library") {
                    Text("Pinned apps and collections can be managed from the Library's options menu.").font(.subheadline)
                    Text("Text size, contrast and reduced motion follow system preferences.").font(.footnote).foregroundStyle(.secondary)
                }
            case .storage:
                Section("Backups") {
                    plannedAction("Make a backup")
                    plannedAction("Review restore")
                }
                Section {
                    plannedAction("Review stored data")
                    plannedAction("Review data deletion")
                } header: { Text("Data management") } footer: {
                    Text("No storage inspection or file operation takes place in this lab. Restores and deletion require their own safety review.")
                }
            case .privacy:
                Section("Permissions") {
                    LabeledContent("Local network",value:"Not checked")
                    LabeledContent("Notifications",value:"Not checked")
                    Text("The real app must explain the purpose of each permission before asking. This lab requests nothing.").font(.footnote).foregroundStyle(.secondary)
                }
                Section("Sharing") {
                    Text("App and repository references are shared by choice. Credentials, signing keys and private app data are excluded from ordinary sharing.")
                }
            case .advanced:
                Section("Advanced study") {
                    Text("Technical details and privacy-preserving diagnostics are being designed separately. No safety overrides.")
                }
            case .about:
                Section {
                    LabeledContent("Build",value:"Settings design lab")
                    Button("How Continuum works") { showGuide = true }
                }
                Section("Built on community work") {
                    Text("LiveContainer")
                    Text("SideStore")
                    Text("BariStore")
                    Text("The production About page will include exact dependency versions and applicable license notices.").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }.navigationTitle(topic.title).navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented:$showGuide) { SettingsGuide() }
        .sheet(isPresented:Binding(get:{actionReview != nil},set:{if !$0 {actionReview = nil}})) {
            NavigationStack {
                VStack(alignment:.leading,spacing:17) {
                    Label(actionReview ?? "Review action",systemImage:"exclamationmark.shield").font(.title2.bold())
                    Text("Not available in this design lab.").font(.headline)
                    Text("Before changing anything, Continuum would show the exact target, a validated plan and the consequences. You would approve separately.").foregroundStyle(.secondary)
                    Text("No account, certificate, app or data has been changed.").font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                }.padding(24).navigationTitle("Review action").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Close") { actionReview = nil } } }
            }.tint(settingsTint)
        }
    }
    private var certificatesPage: some View {
        List {
            Section { Text("No actual certificate is loaded in this preview.") }
            Section { Button("Review certificate revocation",role:.destructive) { actionReview = "Review certificate revocation" } } footer: { Text("Revocation affects apps signed with that certificate. A real action requires an exact target and separately approved plan.") }
        }.navigationTitle("Certificates").navigationBarTitleDisplayMode(.inline)
    }
    func plannedAction(_ name:String) -> some View {
        Button { actionReview = name } label: {
            HStack {
                Text(name).foregroundStyle(.primary)
                Spacer()
                Image(systemName:"chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
        }
    }
}
private struct IconArt: View {
    @Environment(\.colorScheme) private var colorScheme
    let name: String
    let size: CGFloat
    var body: some View {
        Group {
            if let url = Bundle.main.url(forResource:name.lowercased()+"-1024",withExtension:"png",subdirectory:"IconPreviews"),
               let icon = UIImage(contentsOfFile:url.path) {
                Image(uiImage:icon).resizable().aspectRatio(contentMode:.fit)
            } else {
                Text("Unavailable").font(.caption).multilineTextAlignment(.center)
                    .frame(maxWidth:.infinity,maxHeight:.infinity).background(Color(.secondarySystemBackground))
            }
        }.frame(width:size,height:size).clipShape(RoundedRectangle(cornerRadius:size*0.225))
            .overlay { RoundedRectangle(cornerRadius:size*0.225).strokeBorder(.primary.opacity(colorScheme == .dark && name == "Black" ? 0.48 : 0.18),lineWidth:colorScheme == .dark && name == "Black" ? 2 : 1) }
            .accessibilityHidden(true)
    }
}
private struct IconPicker: View {
    @Binding var selection: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var iconColumns: [GridItem] {
        if dynamicTypeSize == .accessibility5 { return [GridItem(.flexible(),spacing:12)] }
        if dynamicTypeSize.isAccessibilitySize { return Array(repeating:GridItem(.flexible(),spacing:12),count:2) }
        return [GridItem(.adaptive(minimum:92),spacing:12)]
    }
    private let icons = ["White","Black","Teal","Midnight","Red","Orange","Green","Purple","Pink","Sand"]
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:20) {
                LazyVGrid(columns:iconColumns,spacing:22) {
                    ForEach(icons,id:\.self) { icon in
                        Button { selection = icon } label: {
                            VStack(spacing:7) {
                                ZStack(alignment:.bottomTrailing) {
                                    IconArt(name:icon,size:76)
                                    if selection == icon {
                                        Image(systemName:"checkmark.circle.fill").font(.system(size:22,weight:.semibold))
                                            .foregroundStyle(settingsTint)
                                            .background(.background,in:Circle()).offset(x:4,y:4)
                                    }
                                }
                                Text(icon).font(.subheadline).foregroundStyle(.primary).fixedSize(horizontal:false,vertical:true).multilineTextAlignment(.center)
                            }.frame(maxWidth:.infinity,minHeight:105)
                        }.buttonStyle(.plain).accessibilityLabel(icon+" icon")
                            .accessibilityAddTraits(selection == icon ? .isSelected : [])
                    }
                }
                Text("Home Screen appearance may vary with system tint and appearance. This preview changes only the selected example, not the installed app icon.").font(.footnote).foregroundStyle(.secondary)
            }.padding(20).frame(maxWidth:660)
        }.navigationTitle("App Icon").navigationBarTitleDisplayMode(.inline)
    }
}
private struct LayoutPreview: View {
    let layout: SettingsLayoutChoice
    let names: Bool
    private let marks = ["globe.americas","book","camera","scribble"]
    private let titles = ["Atlas","Reader","Lens","Studio"]
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            if layout == .list {
                ForEach(0..<4,id:\.self) { index in
                    HStack { mark(index); Text(titles[index]).font(.subheadline); Spacer() }
                }
            } else {
                if layout == .shelf { Text("Pinned").font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
                LazyVGrid(columns:Array(repeating:GridItem(.flexible(minimum:38)),count:4),spacing:12) {
                    ForEach(0..<4,id:\.self) { index in
                        VStack(spacing:5) {
                            mark(index)
                            if names { Text(titles[index]).font(.caption2).lineLimit(2) }
                        }
                    }
                }.padding(layout == .shelf ? 8 : 0)
                    .background(layout == .shelf ? settingsTint.opacity(0.08) : Color.clear,in:RoundedRectangle(cornerRadius:16))
            }
        }.padding(.vertical,8).accessibilityLabel("\(layout.rawValue) layout preview")
    }
    func mark(_ index:Int) -> some View {
        Image(systemName:marks[index]).font(.system(size:19,weight:.medium))
            .foregroundStyle(Color.white).frame(width:42,height:42)
            .background([Color.teal,Color.blue,Color.orange,Color.purple][index],in:RoundedRectangle(cornerRadius:12))
            .accessibilityHidden(true)
    }
}
private struct SettingsGuide: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            TabView {
                page("slider.horizontal.3","Make it yours","Change the Library layout, choose renewal preferences and manage reminders here.")
                page("waveform.path","Know what is happening","Activity explains renewal status and guides recovery. Preferences don't guarantee a method is available.")
                page("lock.shield","Stay in control","Account and data changes require a reviewed plan and separate approval. Technical diagnostics do not disable safety checks.")
            }.tabViewStyle(.page(indexDisplayMode:.always)).indexViewStyle(.page(backgroundDisplayMode:.always))
                .navigationTitle("Settings guide").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Done") { dismiss() } } }
        }.tint(settingsTint)
    }
    func page(_ icon:String,_ title:String,_ description:String) -> some View {
        VStack(spacing:18) {
            Image(systemName:icon).font(.system(size:60,weight:.light)).foregroundStyle(settingsTint)
            Text(title).font(.system(.title,design:.rounded).weight(.bold)).multilineTextAlignment(.center)
            Text(description).multilineTextAlignment(.center).foregroundStyle(.secondary)
        }.padding(28)
    }
}
