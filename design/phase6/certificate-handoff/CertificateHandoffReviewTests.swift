import Foundation

@main struct CertificateHandoffReviewTests {
    static func main() {
        // Synthetic URLs; no certificate, private key, password or account.
        let first = URL(string: "continuum://certificate?test=one")!
        let second = URL(string: "continuum://certificate?test=two")!
        let other = URL(string: "continuum://other")!
        var review = ContinuumCertificateHandoffReview()

        precondition(!review.offer(other))
        precondition(review.pending == nil)
        precondition(review.offer(first))
        precondition(!review.offer(second))
        precondition(review.pending == first)
        precondition(review.take(second, allowed: true) == nil)
        precondition(review.pending == nil)

        precondition(review.offer(first))
        precondition(review.take(first, allowed: false) == nil)
        precondition(review.pending == nil)

        precondition(review.offer(first))
        review.cancel()
        precondition(review.take(first, allowed: true) == nil)

        precondition(review.offer(first))
        precondition(review.take(first, allowed: true) == first)
        precondition(review.take(first, allowed: true) == nil)
        print("Certificate handoff review state checks passed")
    }
}
