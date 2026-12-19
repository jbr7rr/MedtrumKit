import LocalAuthentication

enum AuthorizeBiometrics {
    static func authenticate(success authSuccess: @escaping (Bool) -> Void) {
        let context = LAContext()
        var error: NSError?

        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
            let reason = "We need to unlock your data."

            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
                authSuccess(success)
            }
        } else {
            authSuccess(true)
        }
    }
}
