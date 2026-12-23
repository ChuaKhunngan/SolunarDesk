/*++

Copyright (c) Microsoft Corporation
Copyright (c) SudoMaker (SudoVDA, MIT/CC0)
Copyright (c) SolunarDesk

Abstract:
	SolunarVDD — Windows User-Mode Indirect Display Driver (UMDF 2.25 / IddCx 1.10)
	supporting dynamic virtual displays, custom resolutions & refresh rates,
	and native HDR10 / FP16 on Windows 11 24H2+.

Environment:
	User Mode, UMDF

--*/

#include "Driver.h"
#include "edid.h"

#include <tuple>
#include <list>
#include <iostream>
#include <thread>
#include <mutex>
#include <cmath>

#include <AdapterOption.h>
#include <solunarvdd-ioctl.h>

using namespace std;
using namespace Microsoft::IndirectDisp;
using namespace Microsoft::WRL;
using namespace SOLUNARVDD;

LUID preferredAdapterLuid{};
bool preferredAdapterChanged = false;

std::mutex monitorListOp;
std::queue<size_t> freeConnectorSlots;
std::list<IndirectMonitorContext*> monitorCtxList;

bool isHDRSupported = false;
bool testMode = false;
DWORD watchdogTimeout = 3; // seconds
DWORD watchdogCountdown = 0;
std::thread watchdogThread;

DWORD MaxVirtualMonitorCount = 10;
IDDCX_BITS_PER_COMPONENT SDRBITS = IDDCX_BITS_PER_COMPONENT_8;
IDDCX_BITS_PER_COMPONENT HDRBITS = IDDCX_BITS_PER_COMPONENT_10;

#pragma region SampleMonitors

static const UINT mode_scale_factors[] = {
	100,
	50,
	75,
	125,
	150,
};

static const struct VirtualMonitorMode s_DefaultModes[] = {
	{800, 600, 30000},
	{800, 600, 59940},
	{800, 600, 60000},
	{800, 600, 72000},
	{800, 600, 90000},
	{800, 600, 120000},
	{800, 600, 144000},
	{800, 600, 240000},
	{1280, 720, 30000},
	{1280, 720, 59940},
	{1280, 720, 60000},
	{1280, 720, 72000},
	{1280, 720, 90000},
	{1280, 720, 120000},
	{1280, 720, 144000},
	{1366, 768, 30000},
	{1366, 768, 59940},
	{1366, 768, 60000},
	{1366, 768, 72000},
	{1366, 768, 90000},
	{1366, 768, 120000},
	{1366, 768, 144000},
	{1366, 768, 240000},
	{1920, 1080, 30000},
	{1920, 1080, 59940},
	{1920, 1080, 60000},
	{1920, 1080, 72000},
	{1920, 1080, 90000},
	{1920, 1080, 120000},
	{1920, 1080, 144000},
	{1920, 1080, 240000},
	{1920, 1200, 60000},
	{1920, 1200, 120000},
	{1920, 1200, 144000},
	{1920, 1200, 240000},
	{2560, 1440, 30000},
	{2560, 1440, 59940},
	{2560, 1600, 60000},
	{2560, 1600, 120000},
	{2560, 1600, 144000},
	{2560, 1600, 240000},
	{2880, 1800, 60000},
	{2880, 1800, 120000},
	{2880, 1800, 144000},
	{3840, 2400, 60000},
	{3840, 2400, 120000},
	{2560, 1440, 60000},
	{2560, 1440, 72000},
	{2560, 1440, 90000},
	{2560, 1440, 120000},
	{2560, 1440, 144000},
	{2560, 1440, 240000},
	{3840, 2160, 30000},
	{3840, 2160, 59940},
	{3840, 2160, 60000},
	{3840, 2160, 72000},
	{3840, 2160, 90000},
	{3840, 2160, 120000},
	{3840, 2160, 144000},
	{3840, 2160, 240000},
	// Ultrawide (21:9 / 32:9) modes for SolunarCanvas virtual displays
	{2560, 1080, 60000},
	{2560, 1080, 120000},
	{2560, 1080, 144000},
	{3440, 1440, 60000},
	{3440, 1440, 120000},
	{3440, 1440, 144000},
	{3840, 1600, 60000},
	{3840, 1600, 120000},
	{3840, 1600, 144000},
	{5120, 1440, 60000},
	{5120, 1440, 120000},
	// Native Portrait (9:16 / 10:16) modes for SolunarCanvas virtual displays
	{1080, 1920, 60000},
	{1080, 1920, 120000},
	{1080, 1920, 144000},
	{1200, 1920, 60000},
	{1200, 1920, 120000},
	{1440, 2560, 60000},
	{1440, 2560, 120000},
	{1440, 2560, 144000},
	{1600, 2560, 60000},
	{1600, 2560, 120000},
	{2160, 3840, 60000},
	{2160, 3840, 120000},
};

#pragma endregion

#pragma region helpers

static inline void FillSignalInfo(DISPLAYCONFIG_VIDEO_SIGNAL_INFO& Mode, DWORD Width, DWORD Height, DWORD VSync, bool bMonitorMode)
{
	Mode.totalSize.cx = Mode.activeSize.cx = Width;
	Mode.totalSize.cy = Mode.activeSize.cy = Height;

	Mode.AdditionalSignalInfo.vSyncFreqDivider = bMonitorMode ? 0 : 1;
	Mode.AdditionalSignalInfo.videoStandard = 255;

	DWORD Denominator = 1000;

	if (isHDRSupported) {
		if (VSync < 1000) {
			VSync *= 1000;
		}
	} else {
		if (VSync % 1000 > 500) {
			VSync = (VSync / 1000) + 1;
		} else {
			VSync /= 1000;
		}
		Denominator = 1;
	}

	Mode.vSyncFreq.Numerator = VSync;
	Mode.vSyncFreq.Denominator = Denominator;
	Mode.hSyncFreq.Numerator = VSync * Height;
	Mode.hSyncFreq.Denominator = Denominator;

	Mode.scanLineOrdering = DISPLAYCONFIG_SCANLINE_ORDERING_PROGRESSIVE;

	Mode.pixelRate = ((UINT64)VSync) * ((UINT64)Width) * ((UINT64)Height) / Denominator;
}

static IDDCX_MONITOR_MODE CreateIddCxMonitorMode(DWORD Width, DWORD Height, DWORD VSync, IDDCX_MONITOR_MODE_ORIGIN Origin = IDDCX_MONITOR_MODE_ORIGIN_DRIVER)
{
	IDDCX_MONITOR_MODE Mode = {};
	Mode.Size = sizeof(Mode);
	Mode.Origin = Origin;
	FillSignalInfo(Mode.MonitorVideoSignalInfo, Width, Height, VSync, true);
	return Mode;
}

static IDDCX_MONITOR_MODE2 CreateIddCxMonitorMode2(DWORD Width, DWORD Height, DWORD VSync, IDDCX_MONITOR_MODE_ORIGIN Origin = IDDCX_MONITOR_MODE_ORIGIN_DRIVER)
{
	IDDCX_MONITOR_MODE2 Mode = {};
	Mode.Size = sizeof(Mode);
	Mode.Origin = Origin;
	Mode.BitsPerComponent.Rgb = SDRBITS | HDRBITS;
	FillSignalInfo(Mode.MonitorVideoSignalInfo, Width, Height, VSync, true);
	return Mode;
}

static IDDCX_TARGET_MODE CreateIddCxTargetMode(DWORD Width, DWORD Height, DWORD VSync)
{
	IDDCX_TARGET_MODE Mode = {};
	Mode.Size = sizeof(Mode);
	FillSignalInfo(Mode.TargetVideoSignalInfo.targetVideoSignalInfo, Width, Height, VSync, false);
	return Mode;
}

static IDDCX_TARGET_MODE2 CreateIddCxTargetMode2(DWORD Width, DWORD Height, DWORD VSync)
{
	IDDCX_TARGET_MODE2 Mode = {};
	Mode.Size = sizeof(Mode);
	Mode.BitsPerComponent.Rgb = SDRBITS | HDRBITS;
	FillSignalInfo(Mode.TargetVideoSignalInfo.targetVideoSignalInfo, Width, Height, VSync, false);
	return Mode;
}

#pragma endregion

extern "C" DRIVER_INITIALIZE DriverEntry;

EVT_WDF_DRIVER_UNLOAD SolunarVDDDriverUnload;
EVT_WDF_DRIVER_DEVICE_ADD SolunarVDDDeviceAdd;
EVT_WDF_DEVICE_D0_ENTRY SolunarVDDDeviceD0Entry;

EVT_IDD_CX_ADAPTER_INIT_FINISHED SolunarVDDAdapterInitFinished;
EVT_IDD_CX_ADAPTER_COMMIT_MODES SolunarVDDAdapterCommitModes;

EVT_IDD_CX_PARSE_MONITOR_DESCRIPTION SolunarVDDParseMonitorDescription;
EVT_IDD_CX_MONITOR_GET_DEFAULT_DESCRIPTION_MODES SolunarVDDMonitorGetDefaultModes;
EVT_IDD_CX_MONITOR_QUERY_TARGET_MODES SolunarVDDMonitorQueryModes;

EVT_IDD_CX_MONITOR_ASSIGN_SWAPCHAIN SolunarVDDMonitorAssignSwapChain;
EVT_IDD_CX_MONITOR_UNASSIGN_SWAPCHAIN SolunarVDDMonitorUnassignSwapChain;

EVT_IDD_CX_ADAPTER_QUERY_TARGET_INFO SolunarVDDAdapterQueryTargetInfo;
EVT_IDD_CX_MONITOR_SET_DEFAULT_HDR_METADATA SolunarVDDMonitorSetDefaultHdrMetadata;
EVT_IDD_CX_PARSE_MONITOR_DESCRIPTION2 SolunarVDDParseMonitorDescription2;
EVT_IDD_CX_MONITOR_QUERY_TARGET_MODES2 SolunarVDDMonitorQueryModes2;
EVT_IDD_CX_ADAPTER_COMMIT_MODES2 SolunarVDDAdapterCommitModes2;

EVT_IDD_CX_MONITOR_SET_GAMMA_RAMP SolunarVDDMonitorSetGammaRamp;

struct IndirectDeviceContextWrapper
{
	IndirectDeviceContext* pContext;

	void Cleanup()
	{
		delete pContext;
		pContext = nullptr;
	}
};

struct IndirectMonitorContextWrapper
{
	IndirectMonitorContext* pContext;

	void Cleanup()
	{
		delete pContext;
		pContext = nullptr;
	}
};

WDF_DECLARE_CONTEXT_TYPE(IndirectDeviceContextWrapper);
WDF_DECLARE_CONTEXT_TYPE(IndirectMonitorContextWrapper);

extern "C" BOOL WINAPI DllMain(
	_In_ HINSTANCE hInstance,
	_In_ UINT dwReason,
	_In_opt_ LPVOID lpReserved)
{
	UNREFERENCED_PARAMETER(hInstance);
	UNREFERENCED_PARAMETER(lpReserved);
	UNREFERENCED_PARAMETER(dwReason);

	return TRUE;
}

void LoadSettings() {
	HKEY hKey;
	DWORD bufferSize;
	LONG lResult;

	lResult = RegOpenKeyExW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\SolunarDesk\\SolunarVDD", 0, KEY_READ, &hKey);
	if (lResult != ERROR_SUCCESS) {
		return;
	}

	wchar_t gpuName[128];
	bufferSize = sizeof(gpuName);
	lResult = RegQueryValueExW(hKey, L"gpuName", NULL, NULL, (LPBYTE)gpuName, &bufferSize);
	if (lResult == ERROR_SUCCESS) {
		AdapterOption adapterOpt = AdapterOption();
		adapterOpt.selectGPU(gpuName);

		preferredAdapterLuid = adapterOpt.adapterLuid;
		preferredAdapterChanged = adapterOpt.hasTargetAdapter;
	}

	DWORD _testMode;
	bufferSize = sizeof(DWORD);
	lResult = RegQueryValueExW(hKey, L"testMode", NULL, NULL, (LPBYTE)&_testMode, &bufferSize);
	if (lResult == ERROR_SUCCESS) {
		testMode = !!_testMode;
	}

	DWORD _watchdogTimeout;
	bufferSize = sizeof(DWORD);
	lResult = RegQueryValueExW(hKey, L"watchdog", NULL, NULL, (LPBYTE)&_watchdogTimeout, &bufferSize);
	if (lResult == ERROR_SUCCESS) {
		watchdogTimeout = _watchdogTimeout;
	}

	DWORD _maxMonitorCount;
	bufferSize = sizeof(DWORD);
	lResult = RegQueryValueExW(hKey, L"maxMonitors", NULL, NULL, (LPBYTE)&_maxMonitorCount, &bufferSize);
	if (lResult == ERROR_SUCCESS) {
		MaxVirtualMonitorCount = _maxMonitorCount;
	}

	DWORD _sdrBits;
	bufferSize = sizeof(DWORD);
	lResult = RegQueryValueExW(hKey, L"sdrBits", NULL, NULL, (LPBYTE)&_sdrBits, &bufferSize);
	if (lResult == ERROR_SUCCESS) {
		if (_sdrBits == 10) {
			SDRBITS = IDDCX_BITS_PER_COMPONENT_10;
		}
	}

	DWORD _hdrBits;
	bufferSize = sizeof(DWORD);
	lResult = RegQueryValueExW(hKey, L"hdrBits", NULL, NULL, (LPBYTE)&_hdrBits, &bufferSize);
	if (lResult == ERROR_SUCCESS) {
		if (_hdrBits == 12) {
			HDRBITS = IDDCX_BITS_PER_COMPONENT_12;
		}
	}

	RegCloseKey(hKey);
}

void DisconnectAllMonitors() {
	std::lock_guard<std::mutex> lg(monitorListOp);

	if (monitorCtxList.empty()) {
		return;
	}

	for (auto it = monitorCtxList.begin(); it != monitorCtxList.end(); ++it) {
		auto* ctx = *it;
		freeConnectorSlots.push(ctx->connectorId);
		IddCxMonitorDeparture(ctx->GetMonitor());
	}

	monitorCtxList.clear();
}

void RunWatchdog() {
	if (watchdogTimeout) {
		watchdogCountdown = watchdogTimeout;
		watchdogThread = std::thread([] {
			for (;;) {
				if (watchdogTimeout) {
					Sleep(1000);

					if (!watchdogCountdown || monitorCtxList.empty()) {
						continue;
					}

					watchdogCountdown -= 1;

					if (!watchdogCountdown) {
						DisconnectAllMonitors();
					}
				} else {
					DisconnectAllMonitors();
					return;
				}
			}
		});
	}
}

void SetHighPriority() {
	SetPriorityClass(GetCurrentProcess(), HIGH_PRIORITY_CLASS);
}

_Use_decl_annotations_
extern "C" NTSTATUS DriverEntry(
	PDRIVER_OBJECT  pDriverObject,
	PUNICODE_STRING pRegistryPath
)
{
	LoadSettings();

	WDF_DRIVER_CONFIG Config;
	NTSTATUS Status;

	WDF_OBJECT_ATTRIBUTES Attributes;
	WDF_OBJECT_ATTRIBUTES_INIT(&Attributes);

	WDF_DRIVER_CONFIG_INIT(&Config, SolunarVDDDeviceAdd);
	Config.EvtDriverUnload = SolunarVDDDriverUnload;

	Status = WdfDriverCreate(pDriverObject, pRegistryPath, &Attributes, &Config, WDF_NO_HANDLE);
	if (!NT_SUCCESS(Status))
	{
		return Status;
	}

	RunWatchdog();
	SetHighPriority();

	return Status;
}

_Use_decl_annotations_
void SolunarVDDDriverUnload(_In_ WDFDRIVER) {
	if (watchdogTimeout > 0) {
		watchdogTimeout = 0;
		if (watchdogThread.joinable()) {
			watchdogThread.join();
		}
	} else {
		DisconnectAllMonitors();
	}
}

VOID SolunarVDDIoDeviceControl(
	_In_ WDFDEVICE Device,
	_In_ WDFREQUEST Request,
	_In_ size_t OutputBufferLength,
	_In_ size_t InputBufferLength,
	_In_ ULONG IoControlCode
);

_Use_decl_annotations_
NTSTATUS SolunarVDDDeviceAdd(WDFDRIVER Driver, PWDFDEVICE_INIT pDeviceInit)
{
	NTSTATUS Status = STATUS_SUCCESS;
	WDF_PNPPOWER_EVENT_CALLBACKS PnpPowerCallbacks;

	UNREFERENCED_PARAMETER(Driver);

	WDF_PNPPOWER_EVENT_CALLBACKS_INIT(&PnpPowerCallbacks);
	PnpPowerCallbacks.EvtDeviceD0Entry = SolunarVDDDeviceD0Entry;
	WdfDeviceInitSetPnpPowerEventCallbacks(pDeviceInit, &PnpPowerCallbacks);

	IDD_CX_CLIENT_CONFIG IddConfig;
	IDD_CX_CLIENT_CONFIG_INIT(&IddConfig);

	IddConfig.EvtIddCxDeviceIoControl = SolunarVDDIoDeviceControl;
	IddConfig.EvtIddCxAdapterInitFinished = SolunarVDDAdapterInitFinished;
	IddConfig.EvtIddCxMonitorGetDefaultDescriptionModes = SolunarVDDMonitorGetDefaultModes;
	IddConfig.EvtIddCxMonitorAssignSwapChain = SolunarVDDMonitorAssignSwapChain;
	IddConfig.EvtIddCxMonitorUnassignSwapChain = SolunarVDDMonitorUnassignSwapChain;

	if (IDD_IS_FIELD_AVAILABLE(IDD_CX_CLIENT_CONFIG, EvtIddCxAdapterQueryTargetInfo))
	{
		isHDRSupported = true;
		IddConfig.EvtIddCxAdapterQueryTargetInfo = SolunarVDDAdapterQueryTargetInfo;
		IddConfig.EvtIddCxMonitorSetDefaultHdrMetaData = SolunarVDDMonitorSetDefaultHdrMetadata;
		IddConfig.EvtIddCxParseMonitorDescription2 = SolunarVDDParseMonitorDescription2;
		IddConfig.EvtIddCxMonitorQueryTargetModes2 = SolunarVDDMonitorQueryModes2;
		IddConfig.EvtIddCxAdapterCommitModes2 = SolunarVDDAdapterCommitModes2;
		IddConfig.EvtIddCxMonitorSetGammaRamp = SolunarVDDMonitorSetGammaRamp;
	} else {
		IddConfig.EvtIddCxParseMonitorDescription = SolunarVDDParseMonitorDescription;
		IddConfig.EvtIddCxMonitorQueryTargetModes = SolunarVDDMonitorQueryModes;
		IddConfig.EvtIddCxAdapterCommitModes = SolunarVDDAdapterCommitModes;
	}

	Status = IddCxDeviceInitConfig(pDeviceInit, &IddConfig);
	if (!NT_SUCCESS(Status))
	{
		return Status;
	}

	WDF_OBJECT_ATTRIBUTES Attr;
	WDF_OBJECT_ATTRIBUTES_INIT_CONTEXT_TYPE(&Attr, IndirectDeviceContextWrapper);
	Attr.EvtCleanupCallback = [](WDFOBJECT Object)
	{
		auto* pContext = WdfObjectGet_IndirectDeviceContextWrapper(Object);
		if (pContext)
		{
			pContext->Cleanup();
		}
	};

	WDFDEVICE Device = nullptr;
	Status = WdfDeviceCreate(&pDeviceInit, &Attr, &Device);
	if (!NT_SUCCESS(Status))
	{
		return Status;
	}

	Status = WdfDeviceCreateDeviceInterface(
		Device,
		&SOLUNARVDD_INTERFACE_GUID,
		NULL
	);

	if (!NT_SUCCESS(Status)) {
		return Status;
	}

	Status = IddCxDeviceInitialize(Device);

	auto* pContext = WdfObjectGet_IndirectDeviceContextWrapper(Device);
	pContext->pContext = new IndirectDeviceContext(Device);

	return Status;
}

_Use_decl_annotations_
NTSTATUS SolunarVDDDeviceD0Entry(WDFDEVICE Device, WDF_POWER_DEVICE_STATE PreviousState)
{
	UNREFERENCED_PARAMETER(PreviousState);

	auto* pContext = WdfObjectGet_IndirectDeviceContextWrapper(Device);
	pContext->pContext->InitAdapter();

	return STATUS_SUCCESS;
}

#pragma region Direct3DDevice

Direct3DDevice::Direct3DDevice(LUID AdapterLuid) : AdapterLuid(AdapterLuid) {}

Direct3DDevice::Direct3DDevice() { AdapterLuid = {}; }

HRESULT Direct3DDevice::Init()
{
	HRESULT hr = CreateDXGIFactory2(0, IID_PPV_ARGS(&DxgiFactory));
	if (FAILED(hr))
	{
		return hr;
	}

	hr = DxgiFactory->EnumAdapterByLuid(AdapterLuid, IID_PPV_ARGS(&Adapter));
	if (FAILED(hr))
	{
		return hr;
	}

	hr = D3D11CreateDevice(
		Adapter.Get(),
		D3D_DRIVER_TYPE_UNKNOWN,
		nullptr,
		D3D11_CREATE_DEVICE_BGRA_SUPPORT,
		nullptr,
		0,
		D3D11_SDK_VERSION,
		&Device,
		nullptr,
		&DeviceContext
	);
	if (FAILED(hr))
	{
		return hr;
	}

	return S_OK;
}

#pragma endregion

#pragma region SwapChainProcessor

SwapChainProcessor::SwapChainProcessor(IDDCX_SWAPCHAIN hSwapChain, shared_ptr<Direct3DDevice> Device, HANDLE NewFrameEvent)
	: m_hSwapChain(hSwapChain), m_Device(Device), m_hAvailableBufferEvent(NewFrameEvent)
{
	m_hTerminateEvent.Attach(CreateEvent(nullptr, FALSE, FALSE, nullptr));
	m_hThread.Attach(CreateThread(nullptr, 0, RunThread, this, 0, nullptr));
}

SwapChainProcessor::~SwapChainProcessor()
{
	SetEvent(m_hTerminateEvent.Get());

	if (m_hThread.Get())
	{
		WaitForSingleObject(m_hThread.Get(), INFINITE);
	}
}

DWORD CALLBACK SwapChainProcessor::RunThread(LPVOID Argument)
{
	reinterpret_cast<SwapChainProcessor*>(Argument)->Run();
	return 0;
}

void SwapChainProcessor::Run()
{
	DWORD AvTask = 0;
	HANDLE AvTaskHandle = AvSetMmThreadCharacteristicsW(L"DisplayPostProcessing", &AvTask);

	RunCore();

	WdfObjectDelete((WDFOBJECT)m_hSwapChain);
	m_hSwapChain = nullptr;

	if (AvTaskHandle) {
		AvRevertMmThreadCharacteristics(AvTaskHandle);
	}
}

void SwapChainProcessor::RunCore()
{
	ComPtr<IDXGIDevice> DxgiDevice;
	HRESULT hr = m_Device->Device.As(&DxgiDevice);
	if (FAILED(hr))
	{
		return;
	}

	IDARG_IN_SWAPCHAINSETDEVICE SetDevice = {};
	SetDevice.pDevice = DxgiDevice.Get();

	hr = IddCxSwapChainSetDevice(m_hSwapChain, &SetDevice);
	if (FAILED(hr))
	{
		return;
	}

	for (;;)
	{
		ComPtr<IDXGIResource> AcquiredBuffer;
		IDXGIResource* pSurface = nullptr;

		if (IDD_IS_FUNCTION_AVAILABLE(IddCxSwapChainReleaseAndAcquireBuffer2)) {
			IDARG_IN_RELEASEANDACQUIREBUFFER2 BufferInArgs = {};
			BufferInArgs.Size = sizeof(BufferInArgs);
			IDARG_OUT_RELEASEANDACQUIREBUFFER2 Buffer = {};
			hr = IddCxSwapChainReleaseAndAcquireBuffer2(m_hSwapChain, &BufferInArgs, &Buffer);
			pSurface = Buffer.MetaData.pSurface;
		}
		else
		{
			IDARG_OUT_RELEASEANDACQUIREBUFFER Buffer = {};
			hr = IddCxSwapChainReleaseAndAcquireBuffer(m_hSwapChain, &Buffer);
			pSurface = Buffer.MetaData.pSurface;
		}

		if (hr == E_PENDING)
		{
			HANDLE WaitHandles[] =
			{
				m_hAvailableBufferEvent,
				m_hTerminateEvent.Get()
			};
			DWORD WaitResult = WaitForMultipleObjects(ARRAYSIZE(WaitHandles), WaitHandles, FALSE, 16);
			if (WaitResult == WAIT_OBJECT_0 || WaitResult == WAIT_TIMEOUT)
			{
				continue;
			}
			else if (WaitResult == WAIT_OBJECT_0 + 1)
			{
				break;
			}
			else
			{
				hr = HRESULT_FROM_WIN32(WaitResult);
				break;
			}
		}
		else if (SUCCEEDED(hr))
		{
			AcquiredBuffer.Attach(pSurface);
			AcquiredBuffer.Reset();

			hr = IddCxSwapChainFinishedProcessingFrame(m_hSwapChain);
			if (FAILED(hr))
			{
				break;
			}
		}
		else
		{
			break;
		}
	}
}

#pragma endregion

#pragma region IndirectDeviceContext

IndirectDeviceContext::IndirectDeviceContext(_In_ WDFDEVICE WdfDevice) :
	m_WdfDevice(WdfDevice)
{
	m_Adapter = {};
	for (size_t i = 0; i < MaxVirtualMonitorCount; i++) {
		freeConnectorSlots.push(i);
	}
}

IndirectDeviceContext::~IndirectDeviceContext() {}

void IndirectDeviceContext::InitAdapter()
{
	IDDCX_ADAPTER_CAPS AdapterCaps = {};
	AdapterCaps.Size = sizeof(AdapterCaps);

	if (IDD_IS_FUNCTION_AVAILABLE(IddCxSwapChainReleaseAndAcquireBuffer2)) {
		AdapterCaps.Flags = IDDCX_ADAPTER_FLAGS_CAN_PROCESS_FP16;
	}

	AdapterCaps.MaxMonitorsSupported = MaxVirtualMonitorCount;
	AdapterCaps.EndPointDiagnostics.Size = sizeof(AdapterCaps.EndPointDiagnostics);
	AdapterCaps.EndPointDiagnostics.GammaSupport = IDDCX_FEATURE_IMPLEMENTATION_NONE;
	AdapterCaps.EndPointDiagnostics.TransmissionType = IDDCX_TRANSMISSION_TYPE_WIRED_OTHER;

	AdapterCaps.EndPointDiagnostics.pEndPointFriendlyName = L"SolunarDesk Virtual Display Adapter";
	AdapterCaps.EndPointDiagnostics.pEndPointManufacturerName = L"SolunarDesk";
	AdapterCaps.EndPointDiagnostics.pEndPointModelName = L"SolunarVDD";

	IDDCX_ENDPOINT_VERSION Version = {};
	Version.Size = sizeof(Version);
	Version.MajorVer = 1;
	AdapterCaps.EndPointDiagnostics.pFirmwareVersion = &Version;
	AdapterCaps.EndPointDiagnostics.pHardwareVersion = &Version;

	WDF_OBJECT_ATTRIBUTES Attr;
	WDF_OBJECT_ATTRIBUTES_INIT_CONTEXT_TYPE(&Attr, IndirectDeviceContextWrapper);

	IDARG_IN_ADAPTER_INIT AdapterInit = {};
	AdapterInit.WdfDevice = m_WdfDevice;
	AdapterInit.pCaps = &AdapterCaps;
	AdapterInit.ObjectAttributes = &Attr;

	IDARG_OUT_ADAPTER_INIT AdapterInitOut;
	NTSTATUS Status = IddCxAdapterInitAsync(&AdapterInit, &AdapterInitOut);

	if (NT_SUCCESS(Status))
	{
		m_Adapter = AdapterInitOut.AdapterObject;

		auto* pContext = WdfObjectGet_IndirectDeviceContextWrapper(AdapterInitOut.AdapterObject);
		pContext->pContext = this;
	}
}

void IndirectDeviceContext::SetRenderAdapter(const LUID& AdapterLuid) {
	IDARG_IN_ADAPTERSETRENDERADAPTER inArgs{ AdapterLuid };
	IddCxAdapterSetRenderAdapter(m_Adapter, &inArgs);
}

NTSTATUS IndirectDeviceContext::CreateMonitor(IndirectMonitorContext*& pMonitorContext, uint8_t* edidData, const GUID& containerId, const VirtualMonitorMode& preferredMode) {
	WDF_OBJECT_ATTRIBUTES Attr;
	WDF_OBJECT_ATTRIBUTES_INIT_CONTEXT_TYPE(&Attr, IndirectMonitorContextWrapper);

	IDDCX_MONITOR_INFO MonitorInfo = {};
	MonitorInfo.Size = sizeof(MonitorInfo);
	MonitorInfo.MonitorType = DISPLAYCONFIG_OUTPUT_TECHNOLOGY_HDMI;
	MonitorInfo.ConnectorIndex = (UINT)freeConnectorSlots.front();

	MonitorInfo.MonitorDescription.Size = sizeof(MonitorInfo.MonitorDescription);
	MonitorInfo.MonitorDescription.Type = IDDCX_MONITOR_DESCRIPTION_TYPE_EDID;
	MonitorInfo.MonitorDescription.DataSize = sizeof(edid_base);
	MonitorInfo.MonitorDescription.pData = edidData;
	MonitorInfo.MonitorContainerId = containerId;

	IDARG_IN_MONITORCREATE MonitorCreate = {};
	MonitorCreate.ObjectAttributes = &Attr;
	MonitorCreate.pMonitorInfo = &MonitorInfo;

	IDARG_OUT_MONITORCREATE MonitorCreateOut;
	NTSTATUS Status = IddCxMonitorCreate(m_Adapter, &MonitorCreate, &MonitorCreateOut);
	if (NT_SUCCESS(Status))
	{
		freeConnectorSlots.pop();
		auto* pMonitorContextWrapper = WdfObjectGet_IndirectMonitorContextWrapper(MonitorCreateOut.MonitorObject);
		pMonitorContext = new IndirectMonitorContext(MonitorCreateOut.MonitorObject);
		pMonitorContextWrapper->pContext = pMonitorContext;

		pMonitorContext->monitorGuid = containerId;
		pMonitorContext->connectorId = MonitorInfo.ConnectorIndex;
		pMonitorContext->pEdidData = edidData;
		pMonitorContext->preferredMode = preferredMode;
		pMonitorContext->m_Adapter = m_Adapter;

		IDARG_OUT_MONITORARRIVAL ArrivalOut;
		Status = IddCxMonitorArrival(MonitorCreateOut.MonitorObject, &ArrivalOut);
		if (NT_SUCCESS(Status)) {
			pMonitorContext->adapterLuid = ArrivalOut.OsAdapterLuid;
			pMonitorContext->targetId = ArrivalOut.OsTargetId;
		}
	} else {
		if (edidData && edidData != edid_base) {
			free(edidData);
		}
	}

	return Status;
}

IndirectMonitorContext::IndirectMonitorContext(_In_ IDDCX_MONITOR Monitor) :
	m_Monitor(Monitor)
{
	monitorCtxList.emplace_back(this);
}

IndirectMonitorContext::~IndirectMonitorContext()
{
	UnassignSwapChain();
	if (pEdidData && pEdidData != edid_base) {
		free(pEdidData);
		pEdidData = nullptr;
	}
}

IDDCX_MONITOR IndirectMonitorContext::GetMonitor() const {
	return m_Monitor;
}

void IndirectMonitorContext::AssignSwapChain(const IDDCX_MONITOR& MonitorObject, const IDDCX_SWAPCHAIN& SwapChain, const LUID& RenderAdapter, const HANDLE& NewFrameEvent)
{
	UnassignSwapChain();

	auto Device = make_shared<Direct3DDevice>(RenderAdapter);
	if (FAILED(Device->Init()))
	{
		WdfObjectDelete(SwapChain);
	}
	else
	{
		m_ProcessingThread.reset(new SwapChainProcessor(SwapChain, Device, NewFrameEvent));

		m_hCursorEvent = CreateEventA(nullptr, FALSE, FALSE, nullptr);
		if (!m_hCursorEvent)
		{
			return;
		}

		IDDCX_CURSOR_CAPS cursorInfo = {};
		cursorInfo.Size = sizeof(cursorInfo);
		cursorInfo.ColorXorCursorSupport = IDDCX_XOR_CURSOR_SUPPORT_FULL;
		cursorInfo.AlphaCursorSupport = true;
		cursorInfo.MaxX = 64;
		cursorInfo.MaxY = 64;

		IDARG_IN_SETUP_HWCURSOR hwCursor = {};
		hwCursor.CursorInfo = cursorInfo;
		hwCursor.hNewCursorDataAvailable = m_hCursorEvent;

		(void)IddCxMonitorSetupHardwareCursor(MonitorObject, &hwCursor);
	}
}

void IndirectMonitorContext::UnassignSwapChain()
{
	m_ProcessingThread.reset();
	if (m_hCursorEvent) {
		CloseHandle(m_hCursorEvent);
		m_hCursorEvent = nullptr;
	}
}

#pragma endregion

#pragma region DDI Callbacks

void IndirectDeviceContext::_TestCreateMonitor() {
	auto connectorIndex = freeConnectorSlots.front();
	std::string idx = std::to_string(connectorIndex);
	std::string serialStr = "SVDD061";
	serialStr += idx;
	std::string dispName = "SolunarVDD #";
	dispName += idx;
	GUID containerId;
	CoCreateGuid(&containerId);
	uint8_t* edidData = generate_edid(containerId.Data1, serialStr.c_str(), dispName.c_str());

	VirtualMonitorMode mode{ 1920, 1080, 120000 };

	IndirectMonitorContext* pContext = nullptr;
	CreateMonitor(pContext, edidData, containerId, mode);
}

_Use_decl_annotations_
NTSTATUS SolunarVDDAdapterInitFinished(IDDCX_ADAPTER AdapterObject, const IDARG_IN_ADAPTER_INIT_FINISHED* pInArgs)
{
	if (NT_SUCCESS(pInArgs->AdapterInitStatus)) {
		if (preferredAdapterChanged) {
			IDARG_IN_ADAPTERSETRENDERADAPTER inArgs{ preferredAdapterLuid };
			IddCxAdapterSetRenderAdapter(AdapterObject, &inArgs);
			preferredAdapterChanged = false;
		}
	}

	if (testMode) {
		auto* pDeviceContextWrapper = WdfObjectGet_IndirectDeviceContextWrapper(AdapterObject);
		if (NT_SUCCESS(pInArgs->AdapterInitStatus))
		{
			pDeviceContextWrapper->pContext->_TestCreateMonitor();
		}
	}

	return pInArgs->AdapterInitStatus;
}

_Use_decl_annotations_
NTSTATUS SolunarVDDAdapterCommitModes(IDDCX_ADAPTER AdapterObject, const IDARG_IN_COMMITMODES* pInArgs)
{
	UNREFERENCED_PARAMETER(AdapterObject);
	UNREFERENCED_PARAMETER(pInArgs);
	return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS SolunarVDDAdapterCommitModes2(
	IDDCX_ADAPTER AdapterObject,
	const IDARG_IN_COMMITMODES2* pInArgs
)
{
	UNREFERENCED_PARAMETER(AdapterObject);
	UNREFERENCED_PARAMETER(pInArgs);
	return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS SolunarVDDParseMonitorDescription(const IDARG_IN_PARSEMONITORDESCRIPTION* pInArgs, IDARG_OUT_PARSEMONITORDESCRIPTION* pOutArgs)
{
	if (pInArgs->MonitorDescription.DataSize != sizeof(edid_base))
		return STATUS_INVALID_PARAMETER;

	pOutArgs->MonitorModeBufferOutputCount = (UINT)std::size(s_DefaultModes);

	VirtualMonitorMode* pPreferredMode = nullptr;

	for (auto& it : monitorCtxList) {
		if (memcmp(pInArgs->MonitorDescription.pData, it->pEdidData, sizeof(edid_base)) == 0) {
			if (it->preferredMode.Width) {
				pOutArgs->MonitorModeBufferOutputCount += (UINT)(std::size(mode_scale_factors) * 2);
				pPreferredMode = &it->preferredMode;
			}
			break;
		}
	}

	if (pInArgs->MonitorModeBufferInputCount < pOutArgs->MonitorModeBufferOutputCount)
	{
		return (pInArgs->MonitorModeBufferInputCount > 0) ? STATUS_BUFFER_TOO_SMALL : STATUS_SUCCESS;
	}
	else
	{
		float vsyncMultiplier = 1;

		if (pPreferredMode && pPreferredMode->VSync) {
			float fVSync = (float)pPreferredMode->VSync / 1000.0f;
			vsyncMultiplier = fVSync / roundf(fVSync);
			if (vsyncMultiplier > 1.0f) {
				vsyncMultiplier = 1.0f;
			}
		}

		for (DWORD ModeIndex = 0; ModeIndex < std::size(s_DefaultModes); ModeIndex++) {
			auto vsyncTarget = s_DefaultModes[ModeIndex].VSync;
			if (vsyncMultiplier != 1.0f && !(vsyncTarget % 1000)) {
				vsyncTarget = (DWORD)(vsyncTarget * vsyncMultiplier);
			}
			pInArgs->pMonitorModes[ModeIndex] = CreateIddCxMonitorMode(
				s_DefaultModes[ModeIndex].Width,
				s_DefaultModes[ModeIndex].Height,
				vsyncTarget,
				IDDCX_MONITOR_MODE_ORIGIN_MONITORDESCRIPTOR
			);
		}

		if (pPreferredMode && pPreferredMode->Width) {
			auto width = pPreferredMode->Width;
			auto height = pPreferredMode->Height;
			auto vsync = pPreferredMode->VSync;

			for (uint8_t idx = 0; idx < std::size(mode_scale_factors); idx++) {
				auto scale_factor = mode_scale_factors[idx];
				auto _width = width * scale_factor / 100;
				auto _height = height * scale_factor / 100;

				pInArgs->pMonitorModes[std::size(s_DefaultModes) + idx * 2] = CreateIddCxMonitorMode(
					_width,
					_height,
					vsync,
					IDDCX_MONITOR_MODE_ORIGIN_MONITORDESCRIPTOR
				);

				pInArgs->pMonitorModes[std::size(s_DefaultModes) + idx * 2 + 1] = CreateIddCxMonitorMode(
					_width,
					_height,
					vsync * 2,
					IDDCX_MONITOR_MODE_ORIGIN_MONITORDESCRIPTOR
				);
			}

			pOutArgs->PreferredMonitorModeIdx = (UINT)std::size(s_DefaultModes);
		} else {
			pOutArgs->PreferredMonitorModeIdx = 1;
		}

		return STATUS_SUCCESS;
	}
}

_Use_decl_annotations_
NTSTATUS SolunarVDDParseMonitorDescription2(
	const IDARG_IN_PARSEMONITORDESCRIPTION2* pInArgs,
	IDARG_OUT_PARSEMONITORDESCRIPTION* pOutArgs
)
{
	if (pInArgs->MonitorDescription.DataSize != sizeof(edid_base))
		return STATUS_INVALID_PARAMETER;

	pOutArgs->MonitorModeBufferOutputCount = (UINT)std::size(s_DefaultModes);

	VirtualMonitorMode* pPreferredMode = nullptr;

	for (auto& it : monitorCtxList) {
		if (memcmp(pInArgs->MonitorDescription.pData, it->pEdidData, sizeof(edid_base)) == 0) {
			if (it->preferredMode.Width) {
				pOutArgs->MonitorModeBufferOutputCount += (UINT)(std::size(mode_scale_factors) * 2);
				pPreferredMode = &it->preferredMode;
			}
			break;
		}
	}

	if (pInArgs->MonitorModeBufferInputCount < pOutArgs->MonitorModeBufferOutputCount)
	{
		return (pInArgs->MonitorModeBufferInputCount > 0) ? STATUS_BUFFER_TOO_SMALL : STATUS_SUCCESS;
	}
	else
	{
		float vsyncMultiplier = 1;

		if (pPreferredMode && pPreferredMode->VSync) {
			float fVSync = (float)pPreferredMode->VSync / 1000.0f;
			vsyncMultiplier = fVSync / roundf(fVSync);
			if (vsyncMultiplier > 1.0f) {
				vsyncMultiplier = 1.0f;
			}
		}

		for (DWORD ModeIndex = 0; ModeIndex < std::size(s_DefaultModes); ModeIndex++) {
			auto vsyncTarget = s_DefaultModes[ModeIndex].VSync;
			if (vsyncMultiplier != 1.0f && !(vsyncTarget % 1000)) {
				vsyncTarget = (DWORD)(vsyncTarget * vsyncMultiplier);
			}
			pInArgs->pMonitorModes[ModeIndex] = CreateIddCxMonitorMode2(
				s_DefaultModes[ModeIndex].Width,
				s_DefaultModes[ModeIndex].Height,
				vsyncTarget,
				IDDCX_MONITOR_MODE_ORIGIN_MONITORDESCRIPTOR
			);
		}

		if (pPreferredMode && pPreferredMode->Width) {
			auto width = pPreferredMode->Width;
			auto height = pPreferredMode->Height;
			auto vsync = pPreferredMode->VSync;

			for (uint8_t idx = 0; idx < std::size(mode_scale_factors); idx++) {
				auto scale_factor = mode_scale_factors[idx];
				auto _width = width * scale_factor / 100;
				auto _height = height * scale_factor / 100;

				pInArgs->pMonitorModes[std::size(s_DefaultModes) + idx * 2] = CreateIddCxMonitorMode2(
					_width,
					_height,
					vsync,
					IDDCX_MONITOR_MODE_ORIGIN_MONITORDESCRIPTOR
				);

				pInArgs->pMonitorModes[std::size(s_DefaultModes) + idx * 2 + 1] = CreateIddCxMonitorMode2(
					_width,
					_height,
					vsync * 2,
					IDDCX_MONITOR_MODE_ORIGIN_MONITORDESCRIPTOR
				);
			}

			pOutArgs->PreferredMonitorModeIdx = (UINT)std::size(s_DefaultModes);
		} else {
			pOutArgs->PreferredMonitorModeIdx = 1;
		}

		return STATUS_SUCCESS;
	}
}

_Use_decl_annotations_
NTSTATUS SolunarVDDMonitorGetDefaultModes(IDDCX_MONITOR MonitorObject, const IDARG_IN_GETDEFAULTDESCRIPTIONMODES* pInArgs, IDARG_OUT_GETDEFAULTDESCRIPTIONMODES* pOutArgs)
{
	UNREFERENCED_PARAMETER(MonitorObject);

	pOutArgs->DefaultMonitorModeBufferOutputCount = (UINT)std::size(s_DefaultModes);
	pOutArgs->PreferredMonitorModeIdx = 1;

	if (pInArgs->DefaultMonitorModeBufferInputCount == 0) {
		return STATUS_SUCCESS;
	} else if (pInArgs->DefaultMonitorModeBufferInputCount < pOutArgs->DefaultMonitorModeBufferOutputCount) {
		return STATUS_BUFFER_TOO_SMALL;
	}

	for (DWORD ModeIndex = 0; ModeIndex < std::size(s_DefaultModes); ModeIndex++) {
		pInArgs->pDefaultMonitorModes[ModeIndex] = CreateIddCxMonitorMode(
			s_DefaultModes[ModeIndex].Width,
			s_DefaultModes[ModeIndex].Height,
			s_DefaultModes[ModeIndex].VSync,
			IDDCX_MONITOR_MODE_ORIGIN_DRIVER
		);
	}

	return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS SolunarVDDMonitorQueryModes(IDDCX_MONITOR MonitorObject, const IDARG_IN_QUERYTARGETMODES* pInArgs, IDARG_OUT_QUERYTARGETMODES* pOutArgs)
{
	pOutArgs->TargetModeBufferOutputCount = (UINT)std::size(s_DefaultModes);
	auto* pMonitorContextWrapper = WdfObjectGet_IndirectMonitorContextWrapper(MonitorObject);
	if (pMonitorContextWrapper->pContext->preferredMode.Width) {
		pOutArgs->TargetModeBufferOutputCount += (UINT)(std::size(mode_scale_factors) * 2);
	}

	if (pInArgs->TargetModeBufferInputCount >= pOutArgs->TargetModeBufferOutputCount) {
		vector<IDDCX_TARGET_MODE> TargetModes;

		auto width = pMonitorContextWrapper->pContext->preferredMode.Width;
		auto height = pMonitorContextWrapper->pContext->preferredMode.Height;
		auto vsync = pMonitorContextWrapper->pContext->preferredMode.VSync;

		float vsyncMultiplier = 1.0f;
		if (vsync) {
			float fVSync = (float)vsync / 1000.0f;
			vsyncMultiplier = fVSync / roundf(fVSync);
			if (vsyncMultiplier > 1.0f) {
				vsyncMultiplier = 1.0f;
			}
		}

		for (size_t i = 0; i < std::size(s_DefaultModes); i++) {
			auto vsyncTarget = s_DefaultModes[i].VSync;
			if (vsyncMultiplier != 1.0f && !(vsyncTarget % 1000)) {
				vsyncTarget = (DWORD)(vsyncTarget * vsyncMultiplier);
			}
			TargetModes.push_back(CreateIddCxTargetMode(
				s_DefaultModes[i].Width,
				s_DefaultModes[i].Height,
				vsyncTarget
			));
		}

		if (width) {
			for (uint8_t idx = 0; idx < std::size(mode_scale_factors); idx++) {
				auto scale_factor = mode_scale_factors[idx];
				auto _width = width * scale_factor / 100;
				auto _height = height * scale_factor / 100;

				TargetModes.push_back(CreateIddCxTargetMode(_width, _height, vsync));
				TargetModes.push_back(CreateIddCxTargetMode(_width, _height, vsync * 2));
			}
		}

		copy(TargetModes.begin(), TargetModes.end(), pInArgs->pTargetModes);
	} else if (pInArgs->TargetModeBufferInputCount != 0) {
		return STATUS_BUFFER_TOO_SMALL;
	}

	return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS SolunarVDDMonitorQueryModes2(IDDCX_MONITOR MonitorObject, const IDARG_IN_QUERYTARGETMODES2* pInArgs, IDARG_OUT_QUERYTARGETMODES* pOutArgs)
{
	pOutArgs->TargetModeBufferOutputCount = (UINT)std::size(s_DefaultModes);
	auto* pMonitorContextWrapper = WdfObjectGet_IndirectMonitorContextWrapper(MonitorObject);

	if (pMonitorContextWrapper->pContext->preferredMode.Width) {
		pOutArgs->TargetModeBufferOutputCount += (UINT)(std::size(mode_scale_factors) * 2);
	}

	if (pInArgs->TargetModeBufferInputCount >= pOutArgs->TargetModeBufferOutputCount) {
		vector<IDDCX_TARGET_MODE2> TargetModes;

		auto width = pMonitorContextWrapper->pContext->preferredMode.Width;
		auto height = pMonitorContextWrapper->pContext->preferredMode.Height;
		auto vsync = pMonitorContextWrapper->pContext->preferredMode.VSync;

		float vsyncMultiplier = 1.0f;
		if (vsync) {
			float fVSync = (float)vsync / 1000.0f;
			vsyncMultiplier = fVSync / roundf(fVSync);
			if (vsyncMultiplier > 1.0f) {
				vsyncMultiplier = 1.0f;
			}
		}

		for (size_t i = 0; i < std::size(s_DefaultModes); i++) {
			auto vsyncTarget = s_DefaultModes[i].VSync;
			if (vsyncMultiplier != 1.0f && !(vsyncTarget % 1000)) {
				vsyncTarget = (DWORD)(vsyncTarget * vsyncMultiplier);
			}
			TargetModes.push_back(CreateIddCxTargetMode2(
				s_DefaultModes[i].Width,
				s_DefaultModes[i].Height,
				vsyncTarget
			));
		}

		if (width) {
			for (uint8_t idx = 0; idx < std::size(mode_scale_factors); idx++) {
				auto scale_factor = mode_scale_factors[idx];
				auto _width = width * scale_factor / 100;
				auto _height = height * scale_factor / 100;

				TargetModes.push_back(CreateIddCxTargetMode2(_width, _height, vsync));
				TargetModes.push_back(CreateIddCxTargetMode2(_width, _height, vsync * 2));
			}
		}

		copy(TargetModes.begin(), TargetModes.end(), pInArgs->pTargetModes);
	} else if (pInArgs->TargetModeBufferInputCount != 0) {
		return STATUS_BUFFER_TOO_SMALL;
	}

	return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS SolunarVDDMonitorAssignSwapChain(IDDCX_MONITOR MonitorObject, const IDARG_IN_SETSWAPCHAIN* pInArgs)
{
	auto* pMonitorContextWrapper = WdfObjectGet_IndirectMonitorContextWrapper(MonitorObject);

	if (preferredAdapterChanged) {
		if (memcmp(&pInArgs->RenderAdapterLuid, &preferredAdapterLuid, sizeof(LUID))) {
			IDARG_IN_ADAPTERSETRENDERADAPTER inArgs{ preferredAdapterLuid };
			IddCxAdapterSetRenderAdapter(pMonitorContextWrapper->pContext->m_Adapter, &inArgs);
			return STATUS_GRAPHICS_INDIRECT_DISPLAY_ABANDON_SWAPCHAIN;
		}
		preferredAdapterChanged = false;
	}

	pMonitorContextWrapper->pContext->AssignSwapChain(MonitorObject, pInArgs->hSwapChain, pInArgs->RenderAdapterLuid, pInArgs->hNextSurfaceAvailable);
	return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS SolunarVDDMonitorUnassignSwapChain(IDDCX_MONITOR MonitorObject)
{
	auto* pMonitorContextWrapper = WdfObjectGet_IndirectMonitorContextWrapper(MonitorObject);
	pMonitorContextWrapper->pContext->UnassignSwapChain();
	return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS SolunarVDDAdapterQueryTargetInfo(
	IDDCX_ADAPTER AdapterObject,
	IDARG_IN_QUERYTARGET_INFO* pInArgs,
	IDARG_OUT_QUERYTARGET_INFO* pOutArgs
)
{
	UNREFERENCED_PARAMETER(AdapterObject);
	UNREFERENCED_PARAMETER(pInArgs);
	pOutArgs->TargetCaps = IDDCX_TARGET_CAPS_HIGH_COLOR_SPACE | IDDCX_TARGET_CAPS_WIDE_COLOR_SPACE;
	pOutArgs->DitheringSupport.Rgb = HDRBITS;
	return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS SolunarVDDMonitorSetDefaultHdrMetadata(
	IDDCX_MONITOR MonitorObject,
	const IDARG_IN_MONITOR_SET_DEFAULT_HDR_METADATA* pInArgs
)
{
	UNREFERENCED_PARAMETER(MonitorObject);
	UNREFERENCED_PARAMETER(pInArgs);
	return STATUS_SUCCESS;
}

_Use_decl_annotations_
NTSTATUS SolunarVDDMonitorSetGammaRamp(
	IDDCX_MONITOR MonitorObject,
	const IDARG_IN_SET_GAMMARAMP* pInArgs
)
{
	UNREFERENCED_PARAMETER(MonitorObject);
	UNREFERENCED_PARAMETER(pInArgs);
	return STATUS_SUCCESS;
}

#pragma endregion

VOID SolunarVDDIoDeviceControl(
	_In_ WDFDEVICE Device,
	_In_ WDFREQUEST Request,
	_In_ size_t OutputBufferLength,
	_In_ size_t InputBufferLength,
	_In_ ULONG IoControlCode
)
{
	if (IoControlCode != IOCTL_GET_WATCHDOG) {
		watchdogCountdown = watchdogTimeout;
	}

	NTSTATUS Status = STATUS_INVALID_DEVICE_REQUEST;
	size_t bytesReturned = 0;

	switch (IoControlCode) {
	case IOCTL_ADD_VIRTUAL_DISPLAY: {
		if (InputBufferLength < sizeof(VIRTUAL_DISPLAY_ADD_PARAMS) || OutputBufferLength < sizeof(VIRTUAL_DISPLAY_ADD_OUT)) {
			Status = STATUS_BUFFER_TOO_SMALL;
			break;
		}

		PVIRTUAL_DISPLAY_ADD_PARAMS params = nullptr;
		PVIRTUAL_DISPLAY_ADD_OUT output = nullptr;
		Status = WdfRequestRetrieveInputBuffer(Request, sizeof(VIRTUAL_DISPLAY_ADD_PARAMS), (PVOID*)&params, NULL);
		if (!NT_SUCCESS(Status)) {
			break;
		}

		Status = WdfRequestRetrieveOutputBuffer(Request, sizeof(VIRTUAL_DISPLAY_ADD_OUT), (PVOID*)&output, NULL);
		if (!NT_SUCCESS(Status)) {
			break;
		}

		std::lock_guard<std::mutex> lg(monitorListOp);

		for (auto it = monitorCtxList.begin(); it != monitorCtxList.end(); ++it) {
			auto* ctx = *it;
			if (ctx->monitorGuid == params->MonitorGuid) {
				output->AdapterLuid = ctx->adapterLuid;
				output->TargetId = ctx->targetId;
				bytesReturned = sizeof(VIRTUAL_DISPLAY_ADD_OUT);
				Status = STATUS_SUCCESS;
				goto done;
			}
		}

		if (freeConnectorSlots.empty()) {
			Status = STATUS_TOO_MANY_NODES;
			break;
		}

		if (params->Width > 0 && params->Height > 0 && params->RefreshRate > 0) {
			auto* pDeviceContextWrapper = WdfObjectGet_IndirectDeviceContextWrapper(Device);

			IndirectMonitorContext* pMonitorContext = nullptr;
			char safeDevName[15] = {};
			char safeSerial[15] = {};
			memcpy(safeDevName, params->DeviceName, 14);
			memcpy(safeSerial, params->SerialNumber, 14);
			uint8_t* edidData = generate_edid(params->MonitorGuid.Data1, safeSerial, safeDevName);
			VirtualMonitorMode preferredMode = { params->Width, params->Height, params->RefreshRate };
			if (preferredMode.VSync < 1000) {
				preferredMode.VSync *= 1000;
			}
			Status = pDeviceContextWrapper->pContext->CreateMonitor(pMonitorContext, edidData, params->MonitorGuid, preferredMode);

			if (!NT_SUCCESS(Status)) {
				break;
			}

			output->AdapterLuid = pMonitorContext->adapterLuid;
			output->TargetId = pMonitorContext->targetId;
			bytesReturned = sizeof(VIRTUAL_DISPLAY_ADD_OUT);
		} else {
			Status = STATUS_INVALID_PARAMETER;
		}

		break;
	}
	case IOCTL_REMOVE_VIRTUAL_DISPLAY: {
		if (InputBufferLength < sizeof(VIRTUAL_DISPLAY_REMOVE_PARAMS)) {
			Status = STATUS_BUFFER_TOO_SMALL;
			break;
		}

		PVIRTUAL_DISPLAY_REMOVE_PARAMS params = nullptr;
		Status = WdfRequestRetrieveInputBuffer(Request, sizeof(VIRTUAL_DISPLAY_REMOVE_PARAMS), (PVOID*)&params, NULL);
		if (!NT_SUCCESS(Status)) {
			break;
		}

		Status = STATUS_NOT_FOUND;

		std::lock_guard<std::mutex> lg(monitorListOp);

		for (auto it = monitorCtxList.begin(); it != monitorCtxList.end(); ++it) {
			auto* ctx = *it;
			if (ctx->monitorGuid == params->MonitorGuid) {
				freeConnectorSlots.push(ctx->connectorId);
				IddCxMonitorDeparture(ctx->GetMonitor());
				monitorCtxList.erase(it);
				Status = STATUS_SUCCESS;
				break;
			}
		}

		break;
	}
	case IOCTL_SET_RENDER_ADAPTER: {
		if (InputBufferLength < sizeof(VIRTUAL_DISPLAY_SET_RENDER_ADAPTER_PARAMS)) {
			Status = STATUS_BUFFER_TOO_SMALL;
			break;
		}

		PVIRTUAL_DISPLAY_SET_RENDER_ADAPTER_PARAMS params = nullptr;
		Status = WdfRequestRetrieveInputBuffer(Request, sizeof(VIRTUAL_DISPLAY_SET_RENDER_ADAPTER_PARAMS), (PVOID*)&params, NULL);
		if (!NT_SUCCESS(Status)) {
			break;
		}

		auto* pDeviceContextWrapper = WdfObjectGet_IndirectDeviceContextWrapper(Device);

		preferredAdapterLuid = params->AdapterLuid;
		pDeviceContextWrapper->pContext->SetRenderAdapter(params->AdapterLuid);
		preferredAdapterChanged = true;
		Status = STATUS_SUCCESS;

		break;
	}
	case IOCTL_GET_WATCHDOG: {
		if (OutputBufferLength < sizeof(VIRTUAL_DISPLAY_GET_WATCHDOG_OUT)) {
			Status = STATUS_BUFFER_TOO_SMALL;
			break;
		}

		PVIRTUAL_DISPLAY_GET_WATCHDOG_OUT output = nullptr;
		Status = WdfRequestRetrieveOutputBuffer(Request, sizeof(VIRTUAL_DISPLAY_GET_WATCHDOG_OUT), (PVOID*)&output, NULL);
		if (!NT_SUCCESS(Status)) {
			break;
		}

		output->Timeout = watchdogTimeout;
		output->Countdown = watchdogCountdown;
		bytesReturned = sizeof(VIRTUAL_DISPLAY_GET_WATCHDOG_OUT);
		Status = STATUS_SUCCESS;
		break;
	}
	case IOCTL_DRIVER_PING: {
		Status = STATUS_SUCCESS;
		break;
	}
	case IOCTL_GET_PROTOCOL_VERSION: {
		if (OutputBufferLength < sizeof(VIRTUAL_DISPLAY_GET_PROTOCOL_VERSION_OUT)) {
			Status = STATUS_BUFFER_TOO_SMALL;
			break;
		}

		PVIRTUAL_DISPLAY_GET_PROTOCOL_VERSION_OUT output = nullptr;
		Status = WdfRequestRetrieveOutputBuffer(Request, sizeof(VIRTUAL_DISPLAY_GET_PROTOCOL_VERSION_OUT), (PVOID*)&output, NULL);
		if (!NT_SUCCESS(Status)) {
			break;
		}

		output->Version = VDAProtocolVersion;
		bytesReturned = sizeof(VIRTUAL_DISPLAY_GET_PROTOCOL_VERSION_OUT);
		Status = STATUS_SUCCESS;
		break;
	}
	default:
		break;
	}

done:
	WdfRequestCompleteWithInformation(Request, Status, bytesReturned);
}
