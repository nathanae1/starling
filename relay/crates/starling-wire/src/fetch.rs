//! `POST /events/fetch` request body (`services/lan_network_service.dart`
//! `fetchEventsByIds`).
//!
//! Id-targeted read (STR-03): a follower asks for exactly the event ids its
//! manifest diff found missing, instead of re-pulling a `since` window.
//! Unauthenticated like `GET /events` — it only serves the Owner's stored,
//! already-encrypted payloads. The response is the ordinary `/events`
//! Envelope (no `next` cursor), holding the requested ids that exist,
//! oldest first; unknown ids are silently omitted.

use serde::{Deserialize, Serialize};

/// Most ids one request may carry. Mirrors the phone's `kMaxFetchIds`.
pub const MAX_FETCH_IDS: usize = 200;

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct FetchEventsRequest {
    pub ids: Vec<String>,
}

impl FetchEventsRequest {
    /// `None` when the body isn't a `{ids: [text]}` map or carries more
    /// than [`MAX_FETCH_IDS`] ids.
    pub fn parse(body: &[u8]) -> Option<Self> {
        let req: Self = ciborium::from_reader(body).ok()?;
        (req.ids.len() <= MAX_FETCH_IDS).then_some(req)
    }

    pub fn to_cbor(&self) -> Vec<u8> {
        let mut buf = Vec::new();
        ciborium::into_writer(self, &mut buf).expect("serialize FetchEventsRequest");
        buf
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips_and_caps() {
        let req = FetchEventsRequest {
            ids: vec!["a".into(), "b".into()],
        };
        assert_eq!(FetchEventsRequest::parse(&req.to_cbor()).unwrap().ids, ["a", "b"]);

        let over = FetchEventsRequest {
            ids: (0..=MAX_FETCH_IDS).map(|i| format!("id{i}")).collect(),
        };
        assert!(FetchEventsRequest::parse(&over.to_cbor()).is_none());
        assert!(FetchEventsRequest::parse(&[0xff, 0x00]).is_none());
        assert!(FetchEventsRequest::parse(&[]).is_none());
    }
}
