import SwiftUI

// Simulator-only interface study. No real discovery, transport, signing, or storage.
private let ecosystemTint = Color(red:0.05, green:0.55, blue:0.55)
private struct TransferApp: Identifiable, Hashable {
    let id: String
    let name: String
    let symbol: String
    let source: String?
    let data: String?
    let conflict: Bool
    static let fixtures = [
        Self(id:"atlas",name:"Atlas",symbol:"globe.americas",source:"Field Notes",data:"Saved places · 12 MB",conflict:false),
        Self(id:"studio",name:"Studio",symbol:"scribble",source:"Open Studio",data:"Projects · 28 MB",conflict:false),
        Self(id:"reader",name:"Reader",symbol:"book",source:"Field Notes",data:"Reading list · 4 MB",conflict:true),
        Self(id:"notebook",name:"Notebook",symbol:"note.text",source:nil,data:nil,conflict:false)
    ]
}
private struct TransferRecord: Identifiable {
    let id = UUID()
    let apps: Int
    let data: Int
}
private struct StudyMark: View {
    var symbol: String
    var body: some View {
        Image(systemName:symbol).font(.system(size:21,weight:.medium))
            .foregroundStyle(ecosystemTint).frame(width:52,height:52)
            .background(ecosystemTint.opacity(0.12),in:RoundedRectangle(cornerRadius:15))
            .accessibilityHidden(true)
    }
}
private struct EcosystemStudy: View {
    @State private var history: [TransferRecord] = []
    @State private var panel: Panel?
    enum Panel: String, Identifiable { case share, transfer, devices, mac, info; var id:String { rawValue } }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:24) {
                    HStack {
                        Text("Ecosystem").font(.system(.largeTitle,design:.rounded).weight(.bold)).accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button { panel = .info } label: {
                            Image(systemName:"info.circle").font(.title3).frame(minWidth:44,minHeight:44)
                        }.accessibilityLabel("About Ecosystem")
                    }
                    Button { panel = .share } label: {
                        VStack(alignment:.leading,spacing:16) {
                            HStack {
                                Image(systemName:"square.and.arrow.up").font(.system(size:30,weight:.medium))
                                Spacer()
                                Image(systemName:"arrow.up.right").font(.title3)
                            }
                            Text("Share something great.").font(.system(.title,design:.rounded).weight(.bold))
                            Text("Send app, repository and collection links to someone.").font(.subheadline)
                        }.foregroundStyle(.white)
                            .frame(maxWidth:.infinity,alignment:.leading).padding(22)
                            .background(LinearGradient(colors:[Color(red:0.09,green:0.35,blue:0.36),Color(red:0.04,green:0.19,blue:0.24)],startPoint:.topLeading,endPoint:.bottomTrailing),in:RoundedRectangle(cornerRadius:24))
                    }.buttonStyle(.plain)
                    Button { panel = .transfer } label: {
                        VStack(alignment:.leading,spacing:15) {
                            HStack(spacing:20) {
                                Spacer()
                                Image(systemName:"iphone").font(.system(size:38,weight:.light))
                                Image(systemName:"arrow.right").font(.title2)
                                Image(systemName:"ipad.landscape").font(.system(size:48,weight:.light))
                                Spacer()
                            }.foregroundStyle(ecosystemTint).accessibilityHidden(true)
                            Text("Continue on another device").font(.system(.title2,design:.rounded).weight(.bold)).foregroundStyle(.primary)
                            Text("Choose apps and supported data. Your originals stay here.").font(.subheadline).foregroundStyle(.secondary)
                            HStack { Text("Transfer apps").fontWeight(.semibold); Spacer(); Image(systemName:"arrow.right") }.foregroundStyle(ecosystemTint)
                        }.frame(maxWidth:.infinity,alignment:.leading).padding(20)
                            .background(Color(.secondarySystemBackground),in:RoundedRectangle(cornerRadius:24))
                    }.buttonStyle(.plain)
                    VStack(alignment:.leading,spacing:16) {
                        Text("Connections").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        connection("Your devices","Previously connected devices",symbol:"iphone.and.arrow.forward",panel:.devices)
                        Divider()
                        connection("Mac companion","Optional renewal and recovery assistance",symbol:"laptopcomputer",panel:.mac)
                    }
                    if !history.isEmpty {
                        VStack(alignment:.leading,spacing:12) {
                            Text("Transfer history").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                            ForEach(history) { record in
                                HStack {
                                    StudyMark(symbol:"checkmark.circle")
                                    VStack(alignment:.leading,spacing:4) {
                                        Text("iPad · Preview completed").font(.headline)
                                        Text("\(record.apps) app links · \(record.data) data selections").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                            }
                        }
                    }
                    Text("Design preview · no network or device access").font(.caption).foregroundStyle(.secondary)
                }.padding(20)
            }.navigationBarHidden(true)
            .sheet(item:$panel) { item in
                switch item {
                case .transfer: TransferStudy { history.insert($0,at:0) }
                case .info: InfoStudy()
                case .share: boundary("Share",symbol:"square.and.arrow.up",detail:"The companion design study covers sending app, repository and collection links. The recipient reviews the source before adding anything.")
                case .devices: boundary("Your devices",symbol:"iphone",detail:"No saved devices in this demonstration. An earlier transfer does not mean a device is reachable now.")
                case .mac: boundary("Mac companion",symbol:"laptopcomputer",detail:"Optional future recovery assistance. This study does not connect to a Mac or offer a live renewal method.")
                }
            }
        }.tint(ecosystemTint)
    }
    func connection(_ name:String,_ detail:String,symbol:String,panel item:Panel) -> some View {
        Button { panel = item } label: {
            HStack(spacing:13) {
                StudyMark(symbol:symbol)
                VStack(alignment:.leading,spacing:4) {
                    Text(name).font(.headline).foregroundStyle(.primary)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName:"chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
        }.buttonStyle(.plain)
    }
    func boundary(_ title:String,symbol:String,detail:String) -> some View {
        NavigationStack {
            VStack(spacing:16) {
                StudyMark(symbol:symbol)
                Text(detail).multilineTextAlignment(.center).foregroundStyle(.secondary)
                Button("Done") { panel = nil }.buttonStyle(.bordered)
            }.padding(24).navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        }.tint(ecosystemTint)
    }
}
private struct InfoStudy: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            TabView {
                page("square.and.arrow.up","Share a link","The recipient reviews the original source and installs using their own account.")
                page("ipad.landscape","Keep your originals","Choose apps and supported data to copy. Your destination checks compatibility first.")
                page("laptopcomputer","More ways to recover","A future optional Mac companion may help when validated on-device recovery methods fail.")
            }.tabViewStyle(.page(indexDisplayMode:.always)).indexViewStyle(.page(backgroundDisplayMode:.always))
                .navigationTitle("How Ecosystem works").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Done") { dismiss() } } }
        }.tint(ecosystemTint)
    }
    func page(_ icon:String,_ title:String,_ detail:String) -> some View {
        VStack(spacing:18) {
            Image(systemName:icon).font(.system(size:65,weight:.light)).foregroundStyle(ecosystemTint)
            Text(title).font(.system(.title,design:.rounded).weight(.bold))
            Text(detail).multilineTextAlignment(.center).foregroundStyle(.secondary)
        }.padding(30)
    }
}
private struct TransferStudy: View {
    @Environment(\.dismiss) private var dismiss
    let onFinish: (TransferRecord)->Void
    @State private var step = 0
    @State private var peer = false
    @State private var selected: Set<String> = []
    @State private var data: Set<String> = []
    @State private var finished = false
    private let apps = TransferApp.fixtures
    private var chosen:[TransferApp] { apps.filter { selected.contains($0.id) && $0.source != nil } }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:22) {
                    switch step {
                    case 0: destination
                    case 1: selection
                    case 2: review
                    case 3: receiver
                    default: result
                    }
                }.padding(20).frame(maxWidth:600)
            }
            .safeAreaInset(edge:.bottom,spacing:0) {
                Button(actionTitle) { advance() }.buttonStyle(.borderedProminent)
                    .disabled((step == 0 && !peer) || (step == 1 && chosen.isEmpty))
                    .frame(maxWidth:.infinity).padding(14).background(.regularMaterial)
            }
            .navigationTitle(["Transfer apps","Choose apps","Review transfer","Receiving device","Preview complete"][step])
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button(step == 0 || finished ? "Close" : "Back") {
                        if step == 0 || finished { dismiss() } else { step -= 1 }
                    }
                }
            }
        }.tint(ecosystemTint)
    }
    private var actionTitle:String {
        ["Choose apps","Review transfer","Preview recipient review","Confirm simulated copy","Done"][step]
    }
    private func advance() {
        if step == 0 && !peer { return }
        if step == 1 && chosen.isEmpty { return }
        if step == 3 && !finished {
            finished = true
            onFinish(TransferRecord(apps:chosen.count,data:chosen.filter { data.contains($0.id) && !$0.conflict && $0.data != nil }.count))
        }
        if step == 4 { dismiss() } else { step += 1 }
    }
    private var destination:some View {
        VStack(alignment:.leading,spacing:18) {
            Text("Where are you continuing?").font(.system(.title,design:.rounded).bold())
            Text("Open Continuum on your other device. A real transfer would require an authenticated connection and approval there.").foregroundStyle(.secondary)
            if peer {
                HStack {
                    StudyMark(symbol:"ipad.landscape")
                    VStack(alignment:.leading) {
                        Text("Demo iPad").font(.headline)
                        Text("Simulated nearby device").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName:"checkmark.circle.fill").foregroundStyle(ecosystemTint)
                }.padding(12).background(Color(.secondarySystemBackground),in:RoundedRectangle(cornerRadius:16))
            } else {
                Text("No devices found in this preview").font(.headline)
                Text("Your real devices aren't being searched.").font(.caption).foregroundStyle(.secondary)
                Button("Show a demo iPad") { peer = true }.buttonStyle(.bordered)
            }
        }
    }
    private var selection:some View {
        VStack(alignment:.leading,spacing:18) {
            Text("Take what you need.").font(.system(.title,design:.rounded).bold())
            Text("The other device gets app links. Supported data is optional and off by default.").foregroundStyle(.secondary)
            ForEach(apps) { app in
                VStack(alignment:.leading,spacing:12) {
                    HStack {
                        StudyMark(symbol:app.symbol)
                        VStack(alignment:.leading,spacing:3) {
                            Text(app.name).font(.headline)
                            Text(app.source ?? "No repository source").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if app.source != nil {
                            Button {
                                if selected.contains(app.id) { selected.remove(app.id); data.remove(app.id) } else { selected.insert(app.id) }
                            } label: {
                                Image(systemName:selected.contains(app.id) ? "checkmark.circle.fill" : "circle").font(.title2).foregroundStyle(ecosystemTint).frame(minWidth:44,minHeight:44)
                            }.accessibilityLabel("Select "+app.name).accessibilityAddTraits(selected.contains(app.id) ? .isSelected : [])
                        } else {
                            Text("Unavailable").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if selected.contains(app.id), let detail = app.data {
                        if app.conflict {
                            Label("Existing data on iPad · not copied",systemImage:"exclamationmark.circle").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Toggle(isOn:Binding(get:{ data.contains(app.id) },set:{ value in if value { data.insert(app.id) } else { data.remove(app.id) } })) {
                                Text(detail).font(.subheadline)
                            }.tint(ecosystemTint)
                        }
                    }
                }
                Divider()
            }
        }
    }
    private var review:some View {
        VStack(alignment:.leading,spacing:16) {
            Text("Copy to Demo iPad").font(.system(.title,design:.rounded).bold())
            ForEach(chosen) { app in
                HStack {
                    StudyMark(symbol:app.symbol)
                    VStack(alignment:.leading,spacing:3) {
                        Text(app.name).font(.headline)
                        Text(app.source ?? "").font(.caption).foregroundStyle(.secondary)
                        Text(data.contains(app.id) && !app.conflict ? "App link + selected data" : "App link only").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if chosen.contains(where:{$0.conflict}) {
                Label("Existing destination data will be kept. Conflicting data is excluded.",systemImage:"exclamationmark.circle").foregroundStyle(.secondary)
            }
            Divider()
            LabeledContent("Compatibility",value:"Not checked in this preview")
            LabeledContent("Signing requirements",value:"Not checked")
            Text("The receiving device must review app links, package compatibility, signing requirements and data before accepting. No originals are removed.").font(.subheadline).foregroundStyle(.secondary)
        }
    }
    private var receiver:some View {
        VStack(alignment:.leading,spacing:16) {
            StudyMark(symbol:"ipad.landscape")
            Text("On the receiving device").font(.system(.title,design:.rounded).bold())
            Text("Demo recipient review").font(.headline)
            Text("This simulates the separate confirmation the receiver would see. No device is connected, no checks have actually run, and no data will move.").foregroundStyle(.secondary)
            ForEach(chosen) { app in
                LabeledContent(app.name,value:data.contains(app.id) && !app.conflict ? "Link + data" : "Link")
            }
            Text("Real transfers must stop if verification or compatibility is unknown.").font(.caption).foregroundStyle(.secondary)
        }
    }
    private var result:some View {
        VStack(alignment:.leading,spacing:16) {
            StudyMark(symbol:"checkmark.circle")
            Text("Preview complete").font(.system(.title,design:.rounded).bold())
            Text("Nothing was transferred or installed.").foregroundStyle(.secondary)
            LabeledContent("App links selected",value:String(chosen.count))
            LabeledContent("Data selections",value:String(chosen.filter { data.contains($0.id) && !$0.conflict && $0.data != nil }.count))
            Text("Your original apps and data are unchanged.").font(.subheadline).foregroundStyle(.secondary)
        }
    }
}
@main struct EcosystemLabApp: App {
    var body:some Scene { WindowGroup { EcosystemStudy() } }
}
