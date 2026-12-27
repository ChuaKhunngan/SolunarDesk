// SPDX-License-Identifier: AGPL-3.0-only
// Originally based on RustDesk hwcodec; modified and extended by SolunarDesk Contributors (2026).

pub(crate) mod amf;
pub use crate::control;
pub mod decode;
pub mod encode;
pub(crate) mod ffmpeg;
mod inner;
pub(crate) mod mfx;
pub(crate) mod nv;

pub use crate::control::{
    DecoderControlParams, DecoderTelemetry, EncoderControlParams, EncoderTelemetry,
};

pub(crate) const MAX_ADATERS: usize = 16;

use crate::common::{DataFormat, Driver};
pub use serde;
pub use serde_derive;
use serde_derive::{Deserialize, Serialize};
use std::ffi::c_void;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct FeatureContext {
    pub driver: Driver,
    pub vendor: Driver,
    pub luid: i64,
    pub data_format: DataFormat,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
pub struct DynamicContext {
    /// Optional native GPU device pointer (e.g. `ID3D11Device*` on Windows).
    ///
    /// # Safety Contract
    /// Callers supplying a non-null `ID3D11Device*` MUST have enabled
    /// `ID3D10Multithread::SetMultithreadProtected(TRUE)` on that device before
    /// sharing `DynamicContext` across encoder/capture threads, and MUST keep the
    /// underlying COM object alive (AddRef'd) for the full lifetime of any encoder
    /// created from this context.
    #[serde(skip)]
    pub device: Option<*mut c_void>,
    pub width: i32,
    pub height: i32,
    pub kbitrate: i32,
    pub framerate: i32,
    pub gop: i32,
}

impl DynamicContext {
    #[inline]
    pub fn has_device(&self) -> bool {
        matches!(self.device, Some(ptr) if !ptr.is_null())
    }
}

// SAFETY: `device` is an opaque handle to a multithread-protected native GPU device
// (see field safety contract above); all other fields are plain value types.
unsafe impl Send for DynamicContext {}
unsafe impl Sync for DynamicContext {}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct EncodeContext {
    pub f: FeatureContext,
    pub d: DynamicContext,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct DecodeContext {
    /// Optional native GPU device pointer (e.g. `ID3D11Device*` on Windows).
    ///
    /// # Safety Contract
    /// Same multithread-protection and lifetime invariant as [`DynamicContext::device`]:
    /// the referenced `ID3D11Device` must have `SetMultithreadProtected(TRUE)` enabled
    /// and outlive any decoder initialized with this context.
    #[serde(skip)]
    pub device: Option<*mut c_void>,
    pub driver: Driver,
    pub vendor: Driver,
    pub luid: i64,
    pub data_format: DataFormat,
}

impl DecodeContext {
    #[inline]
    pub fn has_device(&self) -> bool {
        matches!(self.device, Some(ptr) if !ptr.is_null())
    }
}

// SAFETY: `device` is an opaque handle to a multithread-protected native GPU device
// (see field safety contract above); all other fields are plain value types.
unsafe impl Send for DecodeContext {}
unsafe impl Sync for DecodeContext {}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct Available {
    pub e: Vec<FeatureContext>,
    pub d: Vec<DecodeContext>,
}

impl Available {
    pub fn serialize(&self) -> Result<String, ()> {
        match serde_json::to_string_pretty(self) {
            Ok(s) => Ok(s),
            Err(_) => Err(()),
        }
    }

    pub fn deserialize(s: &str) -> Result<Self, ()> {
        match serde_json::from_str(s) {
            Ok(c) => Ok(c),
            Err(_) => Err(()),
        }
    }

    pub fn contains(&self, encode: bool, vendor: Driver, data_format: DataFormat) -> bool {
        if encode {
            self.e
                .iter()
                .any(|f| f.vendor == vendor && f.data_format == data_format)
        } else {
            self.d
                .iter()
                .any(|d| d.vendor == vendor && d.data_format == data_format)
        }
    }
}

#[cfg(test)]
mod tests;
