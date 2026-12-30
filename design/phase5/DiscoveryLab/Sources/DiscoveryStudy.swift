import SwiftUI

// Isolated visual study: fictional repository metadata only. No fetch, install, sign or account access.
struct DiscoveryDemoSource: Identifiable, Hashable {
    let id: String
    let name: String
    static let all = [Self(id: "field", name: "Field Notes"), Self(id: "open", name: "Open Studio"), Self(id: "orbit", name: "Orbit Labs")]
}
struct DiscoveryDemoApp: Identifiable, Hashable {
    let id: String
    let name: String
    let subtitle: String
    let description: String
    let sourceID: String
    let version: String
    let symbol: String
    let tone: Int
    var worldManaged = false
    var installedFromWorld: String? = nil
    var sourceNameFromWorld: String? = nil
    var hueFromWorld: Double? = nil
    var installedVersion: String? { worldManaged ? installedFromWorld : id == "studio" ? "1.4" : id == "reader" ? "3.0" : nil }
    var action: String { installedVersion == nil ? "Get" : installedVersion == version ? "Open" : "Update" }
    // Fictional feed event; a real date must come from validated repository metadata.
    var newListing: Bool { worldManaged ? id == "compass" && installedVersion == nil : id == "atlas" }
    var source: String { sourceNameFromWorld ?? DiscoveryDemoSource.all.first { $0.id == sourceID }?.name ?? "Unknown source" }
    var accent: Color {
        if let hue = hueFromWorld { return Color(hue:hue,saturation:0.58,brightness:0.7) }
        return [Color(red: 0.14, green: 0.46, blue: 0.61),
         Color(red: 0.57, green: 0.35, blue: 0.68),
         Color(red: 0.12, green: 0.57, blue: 0.50),
         Color(red: 0.77, green: 0.40, blue: 0.26)][tone]
    }
    static let all: [Self] = [
        .init(id:"atlas", name:"Atlas", subtitle:"Keep your favorite places close", description:"A quiet place to organize saved locations, ideas, and notes for your next adventure.", sourceID:"field", version:"2.1", symbol:"globe.americas", tone:0),
        .init(id:"studio", name:"Studio", subtitle:"A pocket creative workspace", description:"Collect sketches and organize visual ideas in a lightweight workspace.", sourceID:"open", version:"1.5", symbol:"scribble", tone:1),
        .init(id:"reader", name:"Reader", subtitle:"A calmer reading experience", description:"Keep a personal reading list and organize your articles.", sourceID:"field", version:"3.0", symbol:"book", tone:2),
        .init(id:"orbit", name:"Orbit", subtitle:"Explore a different perspective", description:"A small experimental space for tracking projects and ideas.", sourceID:"orbit", version:"1.8", symbol:"circle.dotted.circle", tone:1),
        .init(id:"lens", name:"Lens", subtitle:"Make room for your photos", description:"A fictional photo organization tool for the Discovery concept.", sourceID:"open", version:"1.2", symbol:"camera.aperture", tone:3)
    ]
}

struct DiscoveryAppMark: View {
    let app: DiscoveryDemoApp
    var size: CGFloat = 52
    var body: some View {
        ContinuumShape.rounded(size * 0.26)
            .fill(app.accent.gradient)
            .overlay { Image(systemName: app.symbol).font(.system(size: size * 0.47, weight: .medium)).foregroundStyle(.white) }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
// Original illustrative artwork for mock entries, not actual app screenshots.
struct DiscoveryDemoArtwork: View {
    let app: DiscoveryDemoApp
    var body: some View {
        GeometryReader { proxy in
            ZStack {
                LinearGradient(colors:[app.accent, app.accent.opacity(0.45), Color(red:0.08,green:0.16,blue:0.23)], startPoint:.topLeading, endPoint:.bottomTrailing)
                Circle().strokeBorder(.white.opacity(0.25), lineWidth:1).frame(width:proxy.size.width * 0.72).offset(x:proxy.size.width * 0.25, y:-35)
                Circle().strokeBorder(.white.opacity(0.20), lineWidth:1).frame(width:proxy.size.width * 0.46).offset(x:-proxy.size.width * 0.18, y:45)
                Image(systemName:app.symbol).font(.system(size:70,weight:.ultraLight)).foregroundStyle(.white.opacity(0.93))
            }.frame(maxWidth:.infinity,maxHeight:.infinity).clipped()
        }.accessibilityHidden(true)
    }
}
struct DiscoveryStudy: View {
    #if CONTINUUM_INTEGRATED
    @EnvironmentObject private var world: ContinuumWorld
    private var sources: [DiscoveryDemoSource] { world.sources.map { .init(id:$0.id,name:$0.name) } }
    private var apps: [DiscoveryDemoApp] {
        world.apps.compactMap { app in
            guard let source = world.source(app) else { return nil }
            let prior = DiscoveryDemoApp.all.first { $0.id == app.id }
            return DiscoveryDemoApp(id:app.id,name:app.name,subtitle:app.id == "compass" ? "Find your next direction" : prior?.subtitle ?? "From "+source.name,description:prior?.description ?? "Fictional repository listing. No actual package or screenshots supplied.",sourceID:source.id,version:app.latest,symbol:app.symbol,tone:0,worldManaged:true,installedFromWorld:app.installed,sourceNameFromWorld:source.name,hueFromWorld:app.hue)
        }
    }
    private func recoveryAction(for app:DiscoveryDemoApp) -> (() -> Void)? {
        guard let entry = world.apps.first(where:{$0.id == app.id}),entry.installed != nil,
              let group = world.group(entry.group),group.readiness != .ready || group.unconfirmed else { return nil }
        return { world.show(.signingGroup(entry.group)) }
    }
    #else
    private var sources: [DiscoveryDemoSource] { DiscoveryDemoSource.all }
    private var apps: [DiscoveryDemoApp] { DiscoveryDemoApp.all }
    private func recoveryAction(for app:DiscoveryDemoApp) -> (() -> Void)? { nil }
    #endif
    @State private var sourceID: String? = nil
    @State private var query = ""
    @State private var showSources = false
    @State private var opened: DiscoveryDemoApp?
    var results: [DiscoveryDemoApp] {
        apps.filter { app in
            (sourceID == nil || app.sourceID == sourceID) &&
            (query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ||
              [app.name, app.subtitle, app.source].contains { $0.localizedCaseInsensitiveContains(query.trimmingCharacters(in:.whitespacesAndNewlines)) })
        }
    }
    var isBrowsing: Bool { query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && sourceID == nil }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading, spacing:22) {
                    HStack {
                        Text("Discover").font(.system(.largeTitle, design:.rounded).weight(.bold)).accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button { showSources = true } label: {
                            Text("\(sources.count) Sources").font(.subheadline.weight(.medium))
                        }
                    }
                    if isBrowsing {
                        let updates = results.filter { $0.action == "Update" }
                        if !updates.isEmpty {
                            Text("Updates for your apps").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                            ForEach(updates) { app in appRow(app) }
                        }
                        if let newApp = results.first(where: { $0.newListing && $0.action == "Get" }) {
                            VStack(alignment:.leading,spacing:10) {
                                Text("New this week").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                                NavigationLink(value:newApp) {
                                    VStack(alignment:.leading,spacing:0) {
                                        ZStack(alignment:.bottomLeading) {
                                            DiscoveryDemoArtwork(app:newApp).frame(height:210)
                                            VStack(alignment:.leading,spacing:5) {
                                                Text(newApp.source).font(.caption.weight(.semibold))
                                                Text(newApp.name).font(.system(.largeTitle,design:.rounded).weight(.bold))
                                                Text(newApp.subtitle).font(.subheadline)
                                            }.foregroundStyle(.white).padding(18)
                                                .frame(maxWidth:.infinity,alignment:.leading)
                                                .background(LinearGradient(colors:[.clear,.black.opacity(0.72)], startPoint:.top,endPoint:.bottom))
                                        }
                                        HStack(spacing:12) {
                                            Text("Added 2 days ago · v"+newApp.version).font(.caption).foregroundStyle(.secondary)
                                            Spacer()
                                            Text("Get").font(.subheadline.weight(.semibold)).foregroundStyle(Color.continuumAction)
                                                .padding(.horizontal,16).padding(.vertical,7).background(Color.continuumAction.opacity(0.13),in:Capsule())
                                        }.padding(14).background(Color(.secondarySystemBackground))
                                    }.clipShape(ContinuumShape.rounded(22))
                                }.buttonStyle(.plain)
                            }
                        }
                        ForEach(sources) { source in
                            let apps = results.filter { $0.sourceID == source.id && $0.action != "Update" && !$0.newListing }
                            if !apps.isEmpty {
                                VStack(alignment:.leading, spacing:14) {
                                    Text(source.name).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                                    ForEach(apps) { app in appRow(app) }
                                }
                            }
                        }
                    } else {
                        HStack {
                            Text(sourceID.flatMap { id in sources.first { $0.id == id }?.name } ?? "Search results")
                                .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                            Spacer()
                            if sourceID != nil { Button("All sources") { sourceID = nil } }
                        }
                        if results.isEmpty { Text("No matching apps").foregroundStyle(.secondary) }
                        ForEach(results) { app in appRow(app) }
                    }
                    Text("Design study · fictional apps, repository dates and illustrations").font(.caption).foregroundStyle(.secondary)
                }.padding(ContinuumLayout.screenInset)
            }.navigationBarHidden(true)
            .safeAreaInset(edge:.bottom,spacing:0) {
                HStack {
                    Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                    TextField("Find an app in your sources",text:$query).autocorrectionDisabled().accessibilityLabel("Search apps")
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName:"xmark.circle.fill") }.accessibilityLabel("Clear search")
                    }
                }.padding(12).background(Color(.secondarySystemBackground),in:Capsule())
                    .padding(.horizontal,ContinuumLayout.screenInset).padding(.vertical,8).background(.regularMaterial)
            }
            .navigationDestination(for:DiscoveryDemoApp.self) { app in DiscoveryAppDetailStudy(app:app,recovery:recoveryAction(for:app)) }
            .alert(item:$opened) { app in
                Alert(title:Text("Open "+app.name),message:Text("Preview only. No app is launched."),dismissButton:.default(Text("Done")))
            }
            .sheet(isPresented:$showSources) {
                NavigationStack {
                    List {
                        Button("All sources") { sourceID = nil; showSources = false }
                        ForEach(sources) { source in
                            Button(source.name) { sourceID = source.id; showSources = false }
                        }
                    }.navigationTitle("Browse by source")
                    .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Done") { showSources = false } } }
                    .safeAreaInset(edge:.bottom) { Text("Source management is a separate study.").font(.caption).padding() }
                }
            }
        }.tint(Color.continuumAction)
    }
    func appRow(_ app:DiscoveryDemoApp) -> some View {
        HStack(spacing:12) {
            NavigationLink(value:app) {
                HStack(spacing:12) {
                    DiscoveryAppMark(app:app)
                    VStack(alignment:.leading,spacing:4) {
                        Text(app.name).font(.headline)
                        if app.action == "Update", let installed = app.installedVersion {
                            Text(installed+" → "+app.version+" · "+app.source).font(.caption).foregroundStyle(.secondary)
                            if recoveryAction(for:app) != nil { Text("Update available · check signing first").font(.caption).foregroundStyle(.secondary) }
                        } else {
                            Text(app.action == "Open" ? "In your Library · "+app.version : app.subtitle).font(.subheadline).foregroundStyle(.secondary)
                            Text(app.source).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength:2)
                }
            }.buttonStyle(.plain)
            if let recover = recoveryAction(for:app) {
                Button(action:recover) { actionLabel("Review") }.buttonStyle(.plain)
            } else if app.action == "Open" {
                Button { opened = app } label: { actionLabel(app.action) }.buttonStyle(.plain)
            } else {
                NavigationLink(value:app) { actionLabel(app.action) }.buttonStyle(.plain)
            }
        }
    }
    func actionLabel(_ title:String) -> some View {
        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.continuumAction)
            .padding(.horizontal,14).padding(.vertical,10)
            .background(Color.continuumAction.opacity(0.13),in:Capsule())
            .frame(minHeight:44)
    }
}
struct DiscoveryAppDetailStudy: View {
    let app: DiscoveryDemoApp
    var recovery: (() -> Void)? = nil
    @State private var review = false
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:20) {
                HStack(alignment:.top,spacing:15) {
                    DiscoveryAppMark(app:app,size:76)
                    VStack(alignment:.leading,spacing:5) {
                        Text(app.name).font(.system(.title,design:.rounded).weight(.bold))
                        Text(app.subtitle).font(.subheadline)
                        Text(app.source+" · Version "+app.version).font(.caption).foregroundStyle(.secondary)
                    }
                }
                
                DiscoveryDemoArtwork(app:app).frame(height:220).clipShape(ContinuumShape.rounded(20))
                Text("Illustrative demo artwork · no repository screenshots supplied").font(.caption).foregroundStyle(.secondary)
                Text("About").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text(app.description)
                Divider()
                Text("Repository").font(.headline)
                LabeledContent("Source",value:app.source)
                LabeledContent("Version",value:app.version)
                LabeledContent("Signing requirements",value:"Not checked")
                if recovery != nil { Text(app.action == "Update" ? "An update is available. Check the existing signing status before reviewing an update plan." : "Check the existing signing status before opening this app.").font(.subheadline).foregroundStyle(.secondary) }
                Text("Whether this app can run inside Continuum or needs its own signature depends on the actual package and account.").font(.caption)
            }.padding(ContinuumLayout.screenInset)
        }.navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge:.bottom) {
            Button(recovery != nil ? "Show recovery" : app.action == "Open" ? "Open (preview)" : app.action == "Update" ? "Review update…" : "Review installation…") { if let recovery { recovery() } else { review = true } }
                .buttonStyle(.borderedProminent).tint(Color.continuumAction)
                .frame(maxWidth:.infinity).padding(12).background(.regularMaterial)
        }
        .sheet(isPresented:$review) {
            NavigationStack {
                VStack(alignment:.leading,spacing:16) {
                    Text("Review "+app.name).font(.title2.bold())
                    Text(app.action == "Open" ? "This is a design preview. No app is launched." : "Before continuing, Continuum would check the selected package, its source and signing requirements, then show a plan for your approval.")
                    if app.action != "Open" { Text("Signing requirements: Not checked").font(.headline) }
                    Text("Preview only. Nothing has been downloaded or signed.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }.padding(24).navigationTitle(app.action == "Open" ? "Open preview" : "Review")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Done") { review = false } } }
            }
        }
    }
}
