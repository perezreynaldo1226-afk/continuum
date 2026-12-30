import SwiftUI

// Simulator-only interface study. No real discovery, transport, signing, or storage.
private struct TransferApp: Identifiable, Hashable {
    let id: String
    let name: String
    let symbol: String
    let source: String?
    let data: String?
    let conflict: Bool
    let destinationIssue: String?
    var selectable: Bool { source != nil && destinationIssue == nil }
    static let fixtures = [
        Self(id:"atlas",name:"Atlas",symbol:"globe.americas",source:"Field Notes",data:"Saved places · 12 MB",conflict:false,destinationIssue:nil),
        Self(id:"studio",name:"Studio",symbol:"scribble",source:"Open Studio",data:"Projects · 28 MB",conflict:false,destinationIssue:"The demo iPad has not confirmed compatibility."),
        Self(id:"reader",name:"Reader",symbol:"book",source:"Field Notes",data:"Reading list · 4 MB",conflict:true,destinationIssue:nil),
        Self(id:"notebook",name:"Notebook",symbol:"note.text",source:nil,data:nil,conflict:false,destinationIssue:"Not from a source, so it can’t be transferred this way yet."),
        Self(id:"orbit",name:"Orbit",symbol:"circle.dotted.circle",source:"Orbit Labs",data:nil,conflict:false,destinationIssue:"This demo version is not compatible with the iPad.")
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
            .foregroundStyle(Color.continuumAction).frame(width:52,height:52)
            .background(Color.continuumAction.opacity(0.12),in:ContinuumShape.rounded(15))
            .accessibilityHidden(true)
    }
}
struct EcosystemStudy: View {
    let shareDestination: AnyView?
    let receiveDestination: AnyView?
    let macDestination: AnyView?
    init(shareDestination: AnyView? = nil, receiveDestination: AnyView? = nil, macDestination: AnyView? = nil) {
        self.shareDestination = shareDestination
        self.receiveDestination = receiveDestination
        self.macDestination = macDestination
    }
    #if CONTINUUM_INTEGRATED
    @EnvironmentObject private var world: ContinuumWorld
    private func receiveFocus() {
        guard world.tab == .ecosystem, world.focus == .macRecovery else { return }
        panel = .mac
        world.settle()
    }
    #endif
    @State private var history: [TransferRecord] = []
    @State private var panel: Panel?
    enum Panel: String, Identifiable { case share, receive, transfer, devices, mac, info; var id:String { rawValue } }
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
                            Text("Share apps or sources").font(.system(.title,design:.rounded).weight(.bold))
                            Text("Send app, repository and collection links to someone.").font(.subheadline)
                        }.foregroundStyle(.white)
                            .frame(maxWidth:.infinity,alignment:.leading).padding(22)
                            .background(LinearGradient(colors:[Color(red:0.09,green:0.35,blue:0.36),Color(red:0.04,green:0.19,blue:0.24)],startPoint:.topLeading,endPoint:.bottomTrailing),in:ContinuumShape.rounded(24))
                    }.buttonStyle(.plain)
                    Button { panel = .transfer } label: {
                        VStack(alignment:.leading,spacing:15) {
                            HStack(spacing:20) {
                                Spacer()
                                Image(systemName:"iphone").font(.system(size:38,weight:.light))
                                Image(systemName:"arrow.right").font(.title2)
                                Image(systemName:"ipad.landscape").font(.system(size:48,weight:.light))
                                Spacer()
                            }.foregroundStyle(Color.continuumAction).accessibilityHidden(true)
                            Text("Continue on another device").font(.system(.title2,design:.rounded).weight(.bold)).foregroundStyle(.primary)
                            Text("Choose apps and supported data. Your originals stay here.").font(.subheadline).foregroundStyle(.secondary)
                            HStack { Text("Transfer apps").fontWeight(.semibold); Spacer(); Image(systemName:"arrow.right") }.foregroundStyle(Color.continuumAction)
                        }.frame(maxWidth:.infinity,alignment:.leading).padding(20)
                            .background(Color(.secondarySystemBackground),in:ContinuumShape.rounded(24))
                    }.buttonStyle(.plain)
                    VStack(alignment:.leading,spacing:16) {
                        Text("Connections").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        if receiveDestination != nil { connection("Review a shared link","Preview a received app or source",symbol:"tray.and.arrow.down",panel:.receive); Divider() }
                        connection("Your devices","Previously connected devices",symbol:"iphone.and.arrow.forward",panel:.devices)
                        Divider()
                        connection("Mac companion","Optional renewal and recovery assistance",symbol:"laptopcomputer",panel:.mac)
                    }
                    if !history.isEmpty {
                        VStack(alignment:.leading,spacing:12) {
                            Text("Transfer history").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                            ForEach(history) { record in
                                HStack {
                                    StudyMark(symbol:"clock")
                                    VStack(alignment:.leading,spacing:4) {
                                        Text("iPad · Request preview").font(.headline)
                                        Text("\(record.apps) app links · \(record.data) data selections").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                            }
                        }
                    }
                    Text("Design preview · no network or device access").font(.caption).foregroundStyle(.secondary)
                }.padding(ContinuumLayout.screenInset)
            }.navigationBarHidden(true)
            #if CONTINUUM_INTEGRATED
            .onAppear { receiveFocus() }
            .onChange(of:world.focus) { _,_ in receiveFocus() }
            .onChange(of:world.tab) { _,_ in receiveFocus() }
            #endif
            .sheet(item:$panel) { item in
                switch item {
                case .transfer: TransferStudy { history.insert($0,at:0) }
                case .info: InfoStudy()
                case .share: if let shareDestination { shareDestination } else { boundary("Share",symbol:"square.and.arrow.up",detail:"The companion design study covers sending app, repository and collection links. The recipient reviews the source before adding anything.") }
                case .receive: if let receiveDestination { receiveDestination }
                case .devices: boundary("Your devices",symbol:"iphone",detail:"No saved devices in this demonstration. An earlier transfer does not mean a device is reachable now.")
                case .mac: if let macDestination { macDestination } else { boundary("Mac companion",symbol:"laptopcomputer",detail:"Optional future recovery assistance. This study does not connect to a Mac or offer a live renewal method.") }
                }
            }
        }.tint(Color.continuumAction)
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
        }.tint(Color.continuumAction)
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
        }.tint(Color.continuumAction)
    }
    func page(_ icon:String,_ title:String,_ detail:String) -> some View {
        VStack(spacing:18) {
            Image(systemName:icon).font(.system(size:65,weight:.light)).foregroundStyle(Color.continuumAction)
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
    #if CONTINUUM_INTEGRATED
    @EnvironmentObject private var world: ContinuumWorld
    private var apps: [TransferApp] {
        world.installed.map { entry in
            let mock = TransferApp.fixtures.first { $0.id == entry.id }
            let source = world.source(entry)?.name
            return TransferApp(id:entry.id,name:entry.name,symbol:entry.symbol,source:source,data:mock?.data,conflict:mock?.conflict ?? false,destinationIssue:source == nil ? "Not from a source, so it can’t be transferred this way yet." : mock == nil ? "The demo iPad has not confirmed compatibility." : mock?.destinationIssue)
        }
    }
    #else
    private let apps = TransferApp.fixtures
    #endif
    private var chosen:[TransferApp] { apps.filter { selected.contains($0.id) && $0.selectable } }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:22) {
                    switch step {
                    case 0: destination
                    case 1: selection
                    case 2: review
                    default: waiting
                    }
                }.padding(ContinuumLayout.screenInset).frame(maxWidth:600)
            }
            .safeAreaInset(edge:.bottom,spacing:0) {
                Button(actionTitle) { advance() }.buttonStyle(.borderedProminent)
                    .disabled((step == 0 && !peer) || (step == 1 && chosen.isEmpty))
                    .frame(maxWidth:.infinity).padding(14).background(.regularMaterial)
            }
            .navigationTitle(["Transfer apps","Choose apps","Review transfer","Waiting for iPad"][step])
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button(step == 0 || finished ? "Close" : "Back") {
                        if step == 0 || finished { dismiss() } else { step -= 1 }
                    }
                }
            }
        }.tint(Color.continuumAction)
    }
    private var actionTitle:String {
        ["Choose apps","Review transfer","Preview transfer request","Done"][step]
    }
    private func advance() {
        if step == 0 && !peer { return }
        if step == 1 && chosen.isEmpty { return }
        if step == 2 && !finished {
            finished = true
            onFinish(TransferRecord(apps:chosen.count,data:chosen.filter { data.contains($0.id) && !$0.conflict && $0.data != nil }.count))
        }
        if step == 3 { dismiss() } else { step += 1 }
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
                    Image(systemName:"checkmark.circle.fill").foregroundStyle(Color.continuumAction)
                }.padding(12).background(Color(.secondarySystemBackground),in:ContinuumShape.rounded(16))
            } else {
                Text("No devices found in this preview").font(.headline)
                Text("Your real devices aren't being searched.").font(.caption).foregroundStyle(.secondary)
                Button("Show a demo iPad") { peer = true }.buttonStyle(.bordered)
            }
        }
    }
    private var selection:some View {
        VStack(alignment:.leading,spacing:18) {
            Text("Choose what to copy").font(.system(.title,design:.rounded).bold())
            Text("Demo iPad checks are simulated. Only eligible app links can be selected. Supported data is optional.").foregroundStyle(.secondary)
            ForEach(apps) { app in
                VStack(alignment:.leading,spacing:12) {
                    HStack {
                        StudyMark(symbol:app.symbol)
                        VStack(alignment:.leading,spacing:3) {
                            Text(app.name).font(.headline)
                            Text(app.source ?? "No repository source").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if app.selectable {
                            Button {
                                if selected.contains(app.id) { selected.remove(app.id); data.remove(app.id) } else { selected.insert(app.id) }
                            } label: {
                                Image(systemName:selected.contains(app.id) ? "checkmark.circle.fill" : "circle").font(.title2).foregroundStyle(Color.continuumAction).frame(minWidth:44,minHeight:44)
                            }.accessibilityLabel("Select "+app.name).accessibilityAddTraits(selected.contains(app.id) ? .isSelected : [])
                        } else {
                            Image(systemName:"minus.circle").foregroundStyle(.secondary).accessibilityLabel("Not selectable")
                        }
                    }
                    if let reason = app.destinationIssue {
                        Text(reason).font(.footnote).foregroundStyle(.secondary)
                    } else if app.conflict {
                        Label("Your iPad already has Reader data. It stays as it is.",systemImage:"exclamationmark.circle").font(.footnote).foregroundStyle(.secondary)
                    } else if selected.contains(app.id), let detail = app.data {
                            Toggle(isOn:Binding(get:{ data.contains(app.id) },set:{ value in if value { data.insert(app.id) } else { data.remove(app.id) } })) {
                                Text(detail).font(.subheadline)
                            }.tint(Color.continuumAction)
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
            LabeledContent("Compatibility",value:"Demo checks only")
            LabeledContent("Signing requirements",value:"Not checked")
            Text("The receiving device must review app links, package compatibility, signing requirements and data before accepting. No originals are removed.").font(.subheadline).foregroundStyle(.secondary)
        }
    }
    private var waiting:some View {
        VStack(alignment:.leading,spacing:16) {
            StudyMark(symbol:"clock")
            Text("Waiting for your iPad").font(.system(.title,design:.rounded).bold())
            Text("In a real transfer, open Continuum on your iPad and review the request there. This iPhone cannot approve on its behalf.").foregroundStyle(.secondary)
            LabeledContent("App links selected",value:String(chosen.count))
            LabeledContent("Data selections",value:String(chosen.filter { data.contains($0.id) && !$0.conflict && $0.data != nil }.count))
            Text("Preview only. No request was sent and nothing was transferred. Your original apps and data are unchanged.").font(.subheadline).foregroundStyle(.secondary)
        }
    }
}
