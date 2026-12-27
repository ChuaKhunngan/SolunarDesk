// Copyright (c) Microsoft Corporation
// Copyright (c) SudoMaker (SudoVDA, MIT/CC0)
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

#pragma once

#include <wrl/client.h>
#include <dxgi.h>
#include <algorithm>
#include <string>
#include <vector>

struct GPUInfo {
    std::wstring name;
    Microsoft::WRL::ComPtr<IDXGIAdapter> adapter;
    DXGI_ADAPTER_DESC desc;
};

inline bool CompareGPUs(const GPUInfo& a, const GPUInfo& b) {
    return a.desc.DedicatedVideoMemory > b.desc.DedicatedVideoMemory;
}

inline std::vector<GPUInfo> getAvailableGPUs() {
    std::vector<GPUInfo> gpus;

    Microsoft::WRL::ComPtr<IDXGIFactory1> factory;
    if (!SUCCEEDED(CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) {
        return gpus;
    }

    for (UINT i = 0;; i++) {
        Microsoft::WRL::ComPtr<IDXGIAdapter> adapter;
        if (!SUCCEEDED(factory->EnumAdapters(i, &adapter))) {
            break;
        }

        DXGI_ADAPTER_DESC desc;
        if (!SUCCEEDED(adapter->GetDesc(&desc))) {
            continue;
        }

        GPUInfo info{ desc.Description, adapter, desc };
        gpus.push_back(info);
    }

    return gpus;
}

class AdapterOption {
public:
    bool hasTargetAdapter{};
    LUID adapterLuid{};
    std::wstring target_name{};
    std::vector<GPUInfo> availableGPUs;

    AdapterOption() {
        availableGPUs = getAvailableGPUs();
    }

    void selectBestGPU() {
        if (availableGPUs.empty()) {
            hasTargetAdapter = false;
            adapterLuid = {};
            return;
        }

        std::sort(availableGPUs.begin(), availableGPUs.end(), CompareGPUs);
        const auto& bestGPU = availableGPUs.front();

        target_name = bestGPU.name;
        adapterLuid = bestGPU.desc.AdapterLuid;
        hasTargetAdapter = true;
    }

    LUID selectGPU(const std::wstring& adapterName) {
        if (!findAndSetAdapter(adapterName)) {
            selectBestGPU();
        }
        return adapterLuid;
    }

private:
    bool findAndSetAdapter(const std::wstring& adapterName) {
        target_name = adapterName;
        for (const auto& gpu : availableGPUs) {
            if (_wcsicmp(gpu.name.c_str(), adapterName.c_str()) == 0) {
                adapterLuid = gpu.desc.AdapterLuid;
                hasTargetAdapter = true;
                return true;
            }
        }

        adapterLuid = {};
        hasTargetAdapter = false;
        return false;
    }
};
