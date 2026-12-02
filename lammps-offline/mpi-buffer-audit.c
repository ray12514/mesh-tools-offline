#include <cuda_runtime_api.h>
#include <mpi.h>
#include <stdatomic.h>
#include <stdio.h>

static atomic_ulong sends;
static atomic_ulong receives;
static atomic_ulong device_sends;
static atomic_ulong device_receives;

static void audit_buffer(const void *buffer, int count, int peer, MPI_Comm comm,
                         atomic_ulong *total, atomic_ulong *device_total)
{
    int rank, relation;
    struct cudaPointerAttributes attributes;

    if (count <= 0 || peer < 0)
        return;

    /* Audited peer numbers must use MPI_COMM_WORLD rank ordering. */
    if (PMPI_Comm_compare(comm, MPI_COMM_WORLD, &relation) != MPI_SUCCESS ||
        (relation != MPI_IDENT && relation != MPI_CONGRUENT) ||
        PMPI_Comm_rank(comm, &rank) != MPI_SUCCESS || peer == rank)
        return;

    atomic_fetch_add_explicit(total, 1, memory_order_relaxed);
    if (buffer && cudaPointerGetAttributes(&attributes, buffer) == cudaSuccess &&
        attributes.type == cudaMemoryTypeDevice)
        atomic_fetch_add_explicit(device_total, 1, memory_order_relaxed);
}

int MPI_Send(const void *buffer, int count, MPI_Datatype datatype, int dest, int tag,
             MPI_Comm comm)
{
    int result = PMPI_Send(buffer, count, datatype, dest, tag, comm);
    if (result == MPI_SUCCESS)
        audit_buffer(buffer, count, dest, comm, &sends, &device_sends);
    return result;
}

int MPI_Irecv(void *buffer, int count, MPI_Datatype datatype, int source, int tag,
              MPI_Comm comm, MPI_Request *request)
{
    int result = PMPI_Irecv(buffer, count, datatype, source, tag, comm, request);
    if (result == MPI_SUCCESS)
        audit_buffer(buffer, count, source, comm, &receives, &device_receives);
    return result;
}

int MPI_Finalize(void)
{
    int rank, name_length;
    char host[MPI_MAX_PROCESSOR_NAME];

    if (PMPI_Comm_rank(MPI_COMM_WORLD, &rank) == MPI_SUCCESS &&
        PMPI_Get_processor_name(host, &name_length) == MPI_SUCCESS) {
        printf("GPU_MPI_AUDIT rank=%d host=%.*s send=%lu recv=%lu device_send=%lu device_recv=%lu\n",
               rank, name_length, host,
               atomic_load_explicit(&sends, memory_order_relaxed),
               atomic_load_explicit(&receives, memory_order_relaxed),
               atomic_load_explicit(&device_sends, memory_order_relaxed),
               atomic_load_explicit(&device_receives, memory_order_relaxed));
        fflush(stdout);
    }

    return PMPI_Finalize();
}
