interface String {
    moduleOnly: 1;
}

function readImportMeta() {
    return import.meta;
}

declare const moduleWrapper: String;
declare const moduleText: string;
moduleWrapper.moduleOnly;
moduleText.moduleOnly;
