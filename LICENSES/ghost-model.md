# 灰字模型 ghost-1.7b-v3

- 底層模型：Qwen3-1.7B-Base（Alibaba Cloud），Apache License 2.0，<https://huggingface.co/Qwen/Qwen3-1.7B-Base>。本模型由它加 LoRA 訓練、合併後壓成 4-bit。
- 訓練資料：以 Gemma 4 26B（Apache-2.0）在本機合成的虛構對話；Common Voice zh-TW 句子（CC0）；`audreyt/sayit-archive-tw`（CC0-1.0）；`openfun/tw-cc-data` 縣市議會逐字稿（CC BY 4.0）。
- 公開語料含真實人名。對外散布模型之前要再檢查。

Apache License 2.0 全文：<https://www.apache.org/licenses/LICENSE-2.0>
