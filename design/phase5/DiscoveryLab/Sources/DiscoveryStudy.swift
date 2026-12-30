import SwiftUI

// Isolated visual study: fictional repository metadata only. No fetch, install, sign or account access.
struct DemoSource: Identifiable, Hashable {
    let id: String
    let name: String
    static let all = [Self(id: "field", name: "Field Notes"), Self(id: "open", name: "Open Studio"), Self(id: "orbit", name: "Orbit Labs")]
}
struct DemoApp: Identifiable, Hashable {
    let id: String
    let name: String
    let subtitle: String
    let description: String
    let sourceID: String
    let version: String
    let symbol: String
    let tone: Int
    var source: String { DemoSource.all.first { $0.id == sourceID }?.name ?? "Unknown source" }
    var accent: Color {
        [Color(red: 0.14, green: 0.46, blue: 0.61),
         Color(red: 0.57, green: 0.35, blue: 0.68),
         Color(red: 0.12, green: 0.57, blue: 0.50),
         Color(red: 0.77, green: 0.40, blue: 0.26)][tone]
    }
    static let all: [Self] = [
        .init(id:"atlas", name:"Atlas", subtitle:"Keep your favorite places close", description:"A quiet place to organize saved locations, ideas, and notes for your next adventure.", sourceID:"field", version:"2.1", symbol:"globe.americas", tone:0),
        .init(id:"studio", name:"Studio", subtitle:"A pocket creative workspace", description:"Collect sketches and organize visual ideas in a lightweight workspace.", sourceID:"open", version:"1.4", symbol:"scribble", tone:1),
        .init(id:"reader", name:"Reader", subtitle:"A calmer reading experience", description:"Keep a personal reading list and organize your articles.", sourceID:"field", version:"3.0", symbol:"book", tone:2),
        .init(id:"orbit", name:"Orbit", subtitle:"Explore a different perspective", description:"A small experimental space for tracking projects and ideas.", sourceID:"orbit", version:"1.8", symbol:"circle.dotted.circle", tone:1),
        .init(id:"lens", name:"Lens", subtitle:"Make room for your photos", description:"A fictional photo organization tool for the Discovery concept.", sourceID:"open", version:"1.2", symbol:"camera.aperture", tone:3)
    ]
}
private let actionTint = Color(red: 0.05, green: 0.55, blue: 0.55)

struct AppMark: View {
    let app: DemoApp
    var size: CGFloat = 52
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26)
            .fill(app.accent.gradient)
            .overlay { Image(systemName: app.symbol).font(.system(size: size * 0.47, weight: .medium)).foregroundStyle(.white) }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
// Original illustrative artwork for mock entries, not actual app screenshots.
struct DemoArtwork: View {
    let app: DemoApp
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
    @State private var sourceID: String? = nil
    @State private var query = ""
    @State private var showSources = false
    var results: [DemoApp] {
        DemoApp.all.filter { app in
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
                    HStack(alignment:.center) {
                        Text("Discover").font(.system(.largeTitle, design:.rounded).weight(.bold)).accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button { showSources = true } label: {
                            Label("Sources", systemImage:"tray.full").font(.subheadline.weight(.medium))
                        }.tint(actionTint)
                    }
                    HStack {
                        Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                        TextField("Find an app",text:$query).autocorrectionDisabled().accessibilityLabel("Search apps")
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName:"xmark.circle.fill") }.accessibilityLabel("Clear search")
                        }
                    }.padding(12).background(.thinMaterial,in:RoundedRectangle(cornerRadius:14))
                    ScrollView(.horizontal, showsIndicators:false) {
                        HStack(spacing:8) {
                            sourceChip(nil, "All sources")
                            ForEach(DemoSource.all) { source in sourceChip(source.id, source.name) }
                        }
                    }
                    if isBrowsing, let featured = results.first {
                        NavigationLink(value:featured) {
                            VStack(alignment:.leading,spacing:0) {
                                ZStack(alignment:.bottomLeading) {
                                    DemoArtwork(app:featured).frame(height:196)
                                    VStack(alignment:.leading,spacing:5) {
                                        Text(featured.source).font(.caption.weight(.semibold))
                                        Text(featured.name).font(.system(.largeTitle,design:.rounded).weight(.bold))
                                        Text(featured.subtitle).font(.subheadline)
                                    }.foregroundStyle(.white).padding(18)
                                        .frame(maxWidth:.infinity,alignment:.leading)
                                        .background(LinearGradient(colors:[.clear,.black.opacity(0.72)], startPoint:.top,endPoint:.bottom))
                                }
                                HStack(spacing:12) {
                                    AppMark(app:featured)
                                    VStack(alignment:.leading,spacing:3) {
                                        Text(featured.name).font(.headline)
                                        Text("Version "+featured.version).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("View").font(.subheadline.weight(.semibold)).foregroundStyle(actionTint)
                                }.padding(14).background(Color(.secondarySystemBackground))
                            }.clipShape(RoundedRectangle(cornerRadius:22))
                        }.buttonStyle(.plain).accessibilityElement(children:.combine)
                        Text("From your repositories").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    } else {
                        Text(sourceID.flatMap { id in DemoSource.all.first { $0.id == id }?.name } ?? "Search results")
                            .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    }
                    let visible = isBrowsing ? Array(results.dropFirst()) : results
                    if visible.isEmpty { Text("No matching apps").foregroundStyle(.secondary) }
                    ForEach(visible) { app in
                        NavigationLink(value:app) {
                            HStack(spacing:12) {
                                AppMark(app:app)
                                VStack(alignment:.leading,spacing:4) {
                                    Text(app.name).font(.headline)
                                    Text(app.subtitle).font(.subheadline).foregroundStyle(.primary)
                                    Text(app.source+" · "+app.version).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength:4)
                                Image(systemName:"chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            }.frame(maxWidth:.infinity,alignment:.leading)
                        }.buttonStyle(.plain)
                        if app.id != visible.last?.id { Divider() }
                    }
                    Text("Fictional repository fixtures · illustration, not real screenshots").font(.caption).foregroundStyle(.secondary)
                }.padding(20)
            }.navigationBarHidden(true)
            .navigationDestination(for:DemoApp.self) { app in AppDetailStudy(app:app) }
            .sheet(isPresented:$showSources) {
                NavigationStack {
                    List(DemoSource.all) { source in
                        Button(source.name) { sourceID = source.id; showSources = false }
                    }.navigationTitle("Your sources")
                    .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Done") { showSources = false } } }
                    .safeAreaInset(edge:.bottom) { Text("Demo sources only. Source management is a separate study.").font(.caption).padding() }
                }
            }
        }.tint(actionTint)
    }
    func sourceChip(_ id:String?,_ label:String) -> some View {
        Button { sourceID = id } label: {
            Text(label).font(.subheadline.weight(.medium)).padding(.horizontal,12).padding(.vertical,9)
                .background(sourceID == id ? actionTint.opacity(0.14) : Color(.secondarySystemBackground),in:Capsule())
                .foregroundStyle(sourceID == id ? actionTint : Color.primary)
        }.buttonStyle(.plain).accessibilityAddTraits(sourceID == id ? .isSelected : [])
    }
}
struct AppDetailStudy: View {
    let app: DemoApp
    @State private var review = false
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:20) {
                HStack(alignment:.top,spacing:15) {
                    AppMark(app:app,size:76)
                    VStack(alignment:.leading,spacing:5) {
                        Text(app.name).font(.system(.title,design:.rounded).weight(.bold))
                        Text(app.subtitle).font(.subheadline)
                        Text(app.source+" · Version "+app.version).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button("Review installation…") { review = true }.buttonStyle(.borderedProminent).tint(actionTint)
                DemoArtwork(app:app).frame(height:220).clipShape(RoundedRectangle(cornerRadius:20))
                Text("Illustrative demo artwork · no repository screenshots supplied").font(.caption).foregroundStyle(.secondary)
                Text("About").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text(app.description)
                Divider()
                Text("Repository").font(.headline)
                LabeledContent("Source",value:app.source)
                LabeledContent("Version",value:app.version)
                LabeledContent("Installation cost",value:"Not calculated")
                Text("App ID and signing requirements depend on the actual package and account. This study does not fetch or install files.").font(.caption)
            }.padding(20)
        }.navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented:$review) {
            NavigationStack {
                VStack(alignment:.leading,spacing:16) {
                    Text("Review "+app.name).font(.title2.bold())
                    Text("Before installing, Continuum would check the selected package, its repository provenance and account requirements, then show a plan for your approval.")
                    Text("App ID cost: Not calculated").font(.headline)
                    Text("Preview only. Nothing has been downloaded or signed.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }.padding(24).navigationTitle("Installation review")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Done") { review = false } } }
            }
        }
    }
}
@main struct DiscoveryLabApp: App {
    var body: some Scene { WindowGroup { DiscoveryStudy() } }
}
