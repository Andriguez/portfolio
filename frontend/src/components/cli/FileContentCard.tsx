import { useFileContent } from "../../hooks/useVfs.ts";
import type { VfsFile } from "../../types/vfs"
import {SafeHtml} from "../SafeHtml.tsx";

export function FileContentCard({ file }: { file: VfsFile }) {
    const content = useFileContent(file);

    if (content.status === "loading") return <div className="loading"> loading..</div>
    if (content.status === "error") return <div className="error">couldn't load this page.</div>

    return (
        <div className="content-card">
            <div className="content-card-title">{content?.title}</div>
            {content?.image && (
                <img src={content.image} alt={content.title} className="content-card-image" />
            )}
            <div className="content-card-body"> <SafeHtml html={content?.body}/></div>
        </div>
    );
}