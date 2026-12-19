import Vapor

/// The status for a response that carries a form re-rendered with an error, or a JSON error the
/// page's script shows. The ingress replaces 400, 401, 403, 404, 409, 413, 500, 502, 503, and 504
/// with the generic error page (`errors-shared-web`), which would hide the message and the
/// visitor's input; 422 passes through.
let formErrorStatus: HTTPStatus = .unprocessableEntity

/// Statuses the ingress's errors middleware replaces (kubernetes/overlays/*/middlewares/errors.yaml).
let ingressInterceptedStatuses: Set<UInt> = [400, 401, 403, 404, 409, 413, 500, 502, 503, 504]
