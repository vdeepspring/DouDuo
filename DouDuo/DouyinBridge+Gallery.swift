import Foundation

extension DouyinBridge {
    private struct GalleryPage: Decodable { let status: Int; let code: Int?; let raw: Int; let items: [DYAweme] }

    /// 相似推荐：拿一条作品要相似的，只留图文。有的作品没有相似推荐（status_code 4），当作空的
    func relatedGalleries(_ id: String) async throws -> [DYAweme] {
        let started = Date()
        let d = try await call(Self.relatedGalleryJS, args: ["id": id], attempts: 1)
        if let c = DYNative.lastReadCaptcha, c.at >= started, c.path.contains("/related/recommend/") { throw DYGalleryError.verify }
        let p = try JSONDecoder().decode(GalleryPage.self, from: d)
        DYLiveModel.log("DDGALLERYMIX http=\(p.status) code=\(p.code ?? -1) raw=\(p.raw) galleries=\(p.items.count)")
        guard p.status == 200, let code = p.code else { throw DYError.blocked("HTTP \(p.status)") }
        guard code == 0 || code == 4 else { throw DYError.bad("相似推荐返回 \(code)") }
        return p.items
    }

    private static let relatedGalleryJS = #"""
    const r = await req('GET', '/aweme/v1/web/related/recommend/?' + q({ related_aweme_id: id, related_rt: '1' }));
    const d = parse(r.t) || {};
    const raw = d.aweme_list || [];
    const items = raw.filter(a => a && a.images && a.images.length && !a.cell_room && !a.is_ads && !a.raw_ad_data).map(mapA);
    return JSON.stringify({ status: r.s, code: d.status_code ?? null, raw: raw.length, items });
    """#
}
